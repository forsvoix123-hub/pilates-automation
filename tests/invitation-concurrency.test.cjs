const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { test } = require("node:test");
const { setTimeout: pause } = require("node:timers/promises");

const connection = process.env.HARMONY_TEST_POSTGRES_URL;
const psql = process.env.HARMONY_TEST_PSQL || "psql";
const migrations = resolve(__dirname, "../supabase/migrations");

test("concurrent invitation redemption in two PostgreSQL sessions links only once", { skip: !connection }, async () => {
  const url = new URL(connection);
  assert.ok(["127.0.0.1", "localhost", "[::1]"].includes(url.hostname));
  assert.equal(url.pathname, "/harmony_invitation_test");
  assert.equal(url.search, "", "Use a disposable local database and a plain connection URL");

  function open(sql) {
    const child = spawn(psql, ["-X", "-qAt", "-v", "ON_ERROR_STOP=1", "--dbname", connection]);
    let output = "";
    let error = "";
    child.stdout.on("data", (chunk) => { output += chunk; });
    child.stderr.on("data", (chunk) => { error += chunk; });
    child.stdin.on("error", () => {});
    const done = new Promise((accept, reject) => {
      child.on("error", reject);
      child.on("close", (code) => accept({ code, output, error }));
    });
    child.stdin.write(sql);
    return { child, done };
  }

  async function run(sql) {
    const process = open(sql);
    process.child.stdin.end();
    const result = await process.done;
    assert.equal(result.code, 0, result.error);
    return result.output.trim();
  }

  // Each run requires a fresh database created on a disposable local cluster.
  const admin = "10000000-0000-4000-8000-000000000001";
  const buyer = "10000000-0000-4000-8000-000000000002";
  const card = "20000000-0000-4000-8000-000000000001";
  await run(`
    create role anon;
    create role authenticated;
    create schema auth;
    create table auth.users (id uuid primary key, email text, email_confirmed_at timestamptz, phone text);
    grant usage on schema auth to authenticated;
    create function auth.uid() returns uuid language sql as
      $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
    create function auth.jwt() returns jsonb language sql as
      $$ select nullif(current_setting('request.jwt.claims', true), '')::jsonb $$;
    ${readFileSync(resolve(migrations, "20261124000100_harmony_schema.sql"), "utf8")}
    ${readFileSync(resolve(migrations, "20261130001600_harmony_client_invitations.sql"), "utf8")}
    insert into auth.users values ('${admin}', 'admin@example.test', now(), null),
      ('${buyer}', 'buyer@example.test', now(), null);
    insert into harmony_private.admin_users values ('${admin}');
    insert into public.clients(id, name, email) values ('${card}', 'Client', 'buyer@example.test');
  `);
  const token = (await run(`
    begin;
    set local role authenticated;
    select set_config('request.jwt.claim.sub', '${admin}', true);
    select token from public.manage_studio_client_invitation('${card}', 'issue');
    commit;
  `)).split(/\r?\n/).at(-1);
  assert.match(token, /^[0-9a-f]{64}$/);
  const claim = `
    begin;
    set local role authenticated;
    select set_config('request.jwt.claim.sub', '${buyer}', true);
    select set_config('request.jwt.claims', jsonb_build_object('email','buyer@example.test',
      'amr',jsonb_build_array(jsonb_build_object('method','otp','timestamp',extract(epoch from clock_timestamp()))))::text, true);
    select public.redeem_studio_client_invitation('${token}');
  `;
  const first = open(claim + "\\echo claim_locked\n");
  const ready = new Promise((accept) => {
    let output = "";
    first.child.stdout.on("data", (chunk) => {
      output += chunk;
      if (output.includes("claim_locked")) accept();
    });
  });
  try {
    await Promise.race([ready, first.done.then((result) => { throw new Error(result.error || "First session ended"); })]);
    const second = open("SET application_name = 'harmony_redeem_second';\n\\set VERBOSITY verbose\n" + claim + "commit;\n");
    second.child.stdin.end();
    try {
      let waiting = false;
      for (let i = 0; i < 20 && !waiting; i += 1) {
        waiting = await run("select exists (select 1 from pg_stat_activity where application_name = 'harmony_redeem_second' and wait_event_type = 'Lock');") === "t";
        if (!waiting) await pause(50);
      }
      assert.equal(waiting, true, "The second session should wait on the first transaction");
    } finally {
      first.child.stdin.end("commit;\n");
      const [winner, loser] = await Promise.all([first.done, second.done]);
      assert.equal(winner.code, 0, winner.error);
      assert.ok(winner.output.includes(card));
      assert.notEqual(loser.code, 0);
      assert.match(loser.error, /HF028/);
    }
  } finally {
    if (!first.child.stdin.writableEnded) first.child.stdin.end("rollback;\n");
  }
  assert.equal(await run(`select count(*) from public.clients where id = '${card}' and auth_user_id = '${buyer}';`), "1");
  assert.equal(await run(`select count(*) from harmony_private.client_invitations where client_id = '${card}' and used_by = '${buyer}';`), "1");
});
