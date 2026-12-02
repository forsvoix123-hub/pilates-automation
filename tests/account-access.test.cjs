const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { test } = require("node:test");
const ts = require("typescript");

const token = "b".repeat(64);
const email = "client@example.test";

function loadActions(db) {
  const source = readFileSync(resolve(__dirname, "../app/access-actions.ts"), "utf8");
  const { outputText } = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS } });
  const exports = {};
  new Function("require", "exports", outputText)((name) => {
    assert.equal(name, "@/lib/supabase/server");
    return { serverClient: async () => db, studioSession: async () => ({ db, userId: "admin-fixture" }) };
  }, exports);
  return exports;
}

function form(entries) {
  const data = new FormData();
  for (const [name, value] of Object.entries(entries)) data.set(name, value);
  return data;
}

test("production invitation uses the configured public HTTPS origin or refuses to issue", async (t) => {
  const previous = { origin: process.env.HARMONY_APP_ORIGIN, mode: process.env.NODE_ENV };
  t.after(() => {
    if (previous.origin === undefined) delete process.env.HARMONY_APP_ORIGIN;
    else process.env.HARMONY_APP_ORIGIN = previous.origin;
    if (previous.mode === undefined) delete process.env.NODE_ENV;
    else process.env.NODE_ENV = previous.mode;
  });
  let issued = 0;
  const { manageClientInvitation } = loadActions({ async rpc(name) {
    assert.equal(name, "manage_studio_client_invitation");
    issued += 1;
    return { data: [{ token, expires_at: "2030-01-01T00:00:00Z" }] };
  } });
  process.env.NODE_ENV = "production";
  for (const origin of [undefined, "http://localhost:3000", "https://studio.example.test/wrong", "https://studio.example.test?next=evil"]) {
    if (origin === undefined) delete process.env.HARMONY_APP_ORIGIN;
    else process.env.HARMONY_APP_ORIGIN = origin;
    assert.ok((await manageClientInvitation("card", "issue")).error);
  }
  assert.equal(issued, 0);
  process.env.HARMONY_APP_ORIGIN = "https://studio.example.test/";
  assert.equal((await manageClientInvitation("card", "issue")).link, `https://studio.example.test/invite#${token}`);
  assert.equal(issued, 1);
});

test("the invitation sends an email code only after validation and changes a password only after redemption", async () => {
  const calls = [];
  let check = false;
  let conflict = true;
  const actions = loadActions({
    async rpc(name, parameters) {
      calls.push(name);
      assert.equal(parameters.p_token, token);
      if (name === "check_studio_client_invitation") return { data: check };
      assert.equal(name, "redeem_studio_client_invitation");
      return { error: conflict ? { code: "HF026" } : null };
    },
    auth: {
      async signInWithOtp(options) { calls.push("send"); assert.deepEqual(options, { email }); return {}; },
      async verifyOtp(options) {
        assert.deepEqual(options, { email, token: "123456", type: "email" });
        calls.push("verify");
        return { data: { session: {} } };
      },
      async updateUser() { calls.push("password"); return {}; },
      async signOut() { calls.push("signOut"); return {}; },
    },
  });
  assert.ok((await actions.requestInvitationCode(token, form({ email }))).error);
  assert.deepEqual(calls, ["check_studio_client_invitation"]);
  check = true;
  assert.equal((await actions.requestInvitationCode(token, form({ email }))).email, email);
  assert.equal(calls.at(-1), "send");
  const input = { email, code: "123456", password: "synthetic-password" };
  assert.ok((await actions.activateInvitation(token, form(input))).error);
  assert.deepEqual(calls.slice(-3), ["verify", "redeem_studio_client_invitation", "signOut"]);
  conflict = false;
  assert.equal((await actions.activateInvitation(token, form({ ...input, keepPassword: "on" }))).activated, true);
  assert.equal(calls.at(-1), "redeem_studio_client_invitation");
  assert.equal((await actions.activateInvitation(token, form(input))).activated, true);
  assert.equal(calls.at(-1), "password");
});

test("password recovery accepts only a verified Supabase recovery code", async () => {
  let codeValid = false;
  const calls = [];
  const actions = loadActions({
    auth: {
      async resetPasswordForEmail(address) { assert.equal(address, email); return { error: { code: "user_not_found" } }; },
      async verifyOtp(options) {
        calls.push(options.type);
        assert.equal(options.email, email);
        assert.equal(options.token, "123456");
        return codeValid ? { data: { session: {} } } : { error: { code: "otp_expired" } };
      },
      async updateUser(value) { calls.push("password"); assert.deepEqual(value, { password: "synthetic-password" }); return {}; },
      async signOut(options) { calls.push("signOut"); assert.deepEqual(options, { scope: "local" }); },
    },
  });
  assert.deepEqual(await actions.requestRecoveryCode(form({ email })), { email });
  const input = { email, code: "123456", password: "synthetic-password" };
  assert.ok((await actions.recoverPassword(form(input))).error);
  assert.deepEqual(calls, ["recovery"]);
  codeValid = true;
  assert.equal((await actions.recoverPassword(form(input))).recovered, true);
  assert.deepEqual(calls, ["recovery", "recovery", "password", "signOut"]);
});
