const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const { readFileSync, readdirSync } = require("node:fs");
const { resolve } = require("node:path");
const { test } = require("node:test");
const { setTimeout: pause } = require("node:timers/promises");

const connection = process.env.HARMONY_SCHEDULE_TEST_POSTGRES_URL;
const psql = process.env.HARMONY_TEST_PSQL || "psql";
const migrations = resolve(__dirname, "../supabase/migrations");

function open(sql) {
  const child = spawn(psql, ["-X", "-qAt", "-v", "ON_ERROR_STOP=1", "--dbname", connection]);
  let output = "", error = "";
  child.stdout.on("data", (chunk) => { output += chunk; });
  child.stderr.on("data", (chunk) => { error += chunk; });
  child.stdin.on("error", () => {});
  const done = new Promise((complete, reject) => {
    child.on("error", reject);
    child.on("close", (code) => complete({ code, output: output.trim(), error }));
  });
  child.stdin.write(sql + "\n");
  return { child, done };
}

async function run(sql) {
  const process = open(sql);
  process.child.stdin.end();
  const result = await process.done;
  assert.equal(result.code, 0, result.error);
  return result.output;
}

async function raceBookings(first, second, expectedError) {
  const winner = open(`${first}\n\\echo booking_saved`);
  try {
    const ready = new Promise((complete) => winner.child.stdout.on("data", (data) => {
      if (String(data).includes("booking_saved")) complete();
    }));
    await Promise.race([ready, winner.done.then((result) => { throw new Error(result.error || "First booking session exited"); })]);
    const loser = open(`set application_name = 'harmony_booking_race';\n\\set VERBOSITY verbose\n${second}\ncommit;`);
    loser.child.stdin.end();
    try {
      let waited = false;
      for (let i = 0; i < 40 && !waited; i += 1) {
        waited = await run("select exists(select 1 from pg_stat_activity where application_name='harmony_booking_race' and wait_event_type='Lock');") === "t";
        if (!waited) await pause(50);
      }
      assert.equal(waited, true, "The second booking must wait for the first transaction");
    } finally {
      winner.child.stdin.end("commit;\n");
      const [committed, rejected] = await Promise.all([winner.done, loser.done]);
      assert.equal(committed.code, 0, committed.error);
      assert.notEqual(rejected.code, 0);
      assert.match(rejected.error, expectedError);
    }
  } finally {
    if (!winner.child.stdin.writableEnded) winner.child.stdin.end("rollback;\n");
  }
}

test("PostgreSQL serializes competing schedule and booking writes", { skip: !connection, timeout: 30000 }, async (t) => {
  const url = new URL(connection);
  assert.equal(url.hostname, "127.0.0.1");
  assert.equal(url.pathname, "/harmony_schedule_test");
  assert.equal(url.search, "");
  const actor = "70000000-0000-4000-8000-000000000001";
  const trainer = "20000000-0000-4000-8000-000000000001";
  const service = "30000000-0000-4000-8000-000000000001";
  await run(`
    create role anon;
    create role authenticated;
    create schema auth;
    create table auth.users (id uuid primary key, email text, email_confirmed_at timestamptz, phone text);
    grant usage on schema auth to authenticated;
    create function auth.uid() returns uuid language sql as
      $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
    create function auth.jwt() returns jsonb language sql as $$ select '{}'::jsonb $$;
    ${readdirSync(migrations).filter((file) => file.endsWith(".sql")).sort()
      .map((file) => readFileSync(resolve(migrations, file), "utf8")).join("\n")}
    ${readFileSync(resolve(migrations, "../seed.sql"), "utf8")}
    insert into auth.users(id) values ('${actor}');
    insert into harmony_private.admin_users values ('${actor}');
    update public.services set kind='group',max_capacity=5,booking_policy='membership_auto',free_cancellation_hours=6 where id='${service}';
  `);
  const admin = `begin; set local role authenticated; set local request.jwt.claim.sub = '${actor}';`;
  const day = await run("select current_date + 90;");
  const template = await run(`${admin}
    select public.save_schedule_template(null,'${service}','${trainer}',array[extract(isodow from date '${day}')::int],
      '10:00','${day}',null,true); commit;`);
  const selection = await run(`${admin} select jsonb_object_agg(local_date,revision)
    from public.preview_schedule_template('${template}','${day}',1) where status='ready'; commit;`);
  assert.match(selection, /^\{/);
  const manual = open(`${admin}
    insert into public.classes(service_id,trainer_id,starts_at,kind,capacity)
    values('${service}','${trainer}',timestamp '${day} 10:15' at time zone 'Europe/Belgrade','group',5);
    \\echo first_inserted`);
  try {
    const ready = new Promise((complete) => manual.child.stdout.on("data", (data) => {
      if (String(data).includes("first_inserted")) complete();
    }));
    await Promise.race([ready, manual.done.then((result) => { throw new Error(result.error || "Manual session exited"); })]);
    const generation = open(`set application_name = 'harmony_schedule_race';
      \\set VERBOSITY verbose
      ${admin} select public.generate_schedule_template('${template}','${day}',1,'${selection}'); commit;`);
    generation.child.stdin.end();
    try {
      let waited = false;
      for (let i = 0; i < 20 && !waited; i += 1) {
        waited = await run("select exists(select 1 from pg_stat_activity where application_name='harmony_schedule_race' and wait_event_type='Lock');") === "t";
        if (!waited) await pause(50);
      }
      assert.equal(waited, true, "Generation should wait on the overlapping manual insert");
    } finally {
      manual.child.stdin.end("commit;\n");
      const [winner, loser] = await Promise.all([manual.done, generation.done]);
      assert.equal(winner.code, 0, winner.error);
      assert.notEqual(loser.code, 0);
      assert.match(loser.error, /HF031/);
    }
  } finally {
    if (!manual.child.stdin.writableEnded) manual.child.stdin.end("rollback;\n");
  }
  assert.equal(await run(`select count(*) from public.classes where trainer_id='${trainer}'
    and (starts_at at time zone 'Europe/Belgrade')::date=date '${day}';`), "1");

  const [alice, bob, carol] = ["2", "3", "4"].map((digit) => `70000000-0000-4000-8000-00000000000${digit}`);
  const pass = "70000000-0000-4000-8000-000000000005";
  const [lastSeat, firstClass, secondClass] = ["6", "7", "8"].map((digit) => `70000000-0000-4000-8000-00000000000${digit}`);
  await run(`
    insert into auth.users(id) values ('${alice}'), ('${bob}'), ('${carol}');
    insert into public.clients(id,auth_user_id,name) values
      ('${alice}','${alice}','Alice'), ('${bob}','${bob}','Bob'), ('${carol}','${carol}','Carol');
    insert into public.memberships(id,client_id,name,total_sessions,remaining_sessions,direction,starts_on,expires_on)
      values ('${pass}','${carol}','Last visit',1,1,'pilates',current_date,current_date+100);
    insert into public.classes(id,service_id,trainer_id,starts_at,kind,capacity) values
      ('${lastSeat}','${service}','${trainer}',timestamp '${day} 13:00' at time zone 'Europe/Belgrade','group',5),
      ('${firstClass}','${service}','${trainer}',timestamp '${day} 15:00' at time zone 'Europe/Belgrade','group',5),
      ('${secondClass}','${service}','${trainer}',timestamp '${day} 17:00' at time zone 'Europe/Belgrade','group',5);
    with fillers as (insert into public.clients(name) select 'Seat filler ' || n from generate_series(1,4) n returning id)
      insert into public.bookings(client_id,class_id,status) select id,'${lastSeat}','pending' from fillers;
  `);
  const book = (client, slot) => `begin; set local role authenticated; set local request.jwt.claim.sub='${client}';
    select (public.create_booking('${slot}')).status;`;
  await t.test("two clients compete for one seat", async () => {
    await raceBookings(book(alice, lastSeat), book(bob, lastSeat), /23514.*Class is full/);
    assert.equal(await run(`select occupied_seats from public.classes where id='${lastSeat}';`), "5");
    assert.equal(await run(`select count(*) from public.bookings where class_id='${lastSeat}' and client_id in ('${alice}','${bob}');`), "1");
  });
  await t.test("one client competes for the last available visit on two classes", async () => {
    await raceBookings(book(carol, firstClass), book(carol, secondClass), /HF001/);
    assert.equal(await run(`select remaining_sessions,reserved_sessions from public.memberships where id='${pass}';`), "1|1");
    assert.equal(await run(`select status from public.bookings where membership_id='${pass}';`), "confirmed");
    assert.equal(await run(`select occupied_seats from public.classes where id='${secondClass}';`), "0");
  });
});
