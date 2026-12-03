const assert = require("node:assert/strict");
const { createHmac } = require("node:crypto");
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { test } = require("node:test");
const ts = require("typescript");

function load(path, imports = {}) {
  const source = readFileSync(resolve(__dirname, "..", path), "utf8");
  const { outputText } = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
  });
  const exports = {};
  new Function("require", "exports", outputText)((id) => imports[id] ?? require(id), exports);
  return exports;
}

const init = load("lib/telegram/init-data.ts");
const token = "123456:synthetic_telegram_token";
const timestamp = 1800000000;
const user = JSON.stringify({ id: 1234567890123, first_name: "Test" });
function signed(date = timestamp, botToken = token, userJson = user) {
  const fields = new URLSearchParams({ user: userJson, auth_date: String(date), query_id: "test", signature: "synthetic_ed25519_field" });
  const canonical = new URLSearchParams(fields);
  canonical.sort();
  const body = [...canonical].map(([key, value]) => `${key}=${value}`).join("\n");
  const key = createHmac("sha256", "WebAppData").update(botToken).digest();
  fields.set("hash", createHmac("sha256", key).update(body).digest("hex"));
  return fields;
}

test("Telegram verifier enforces the bot signature, immutable ID and time window", () => {
  const fields = signed();
  const check = (raw) => init.verifyTelegramInitData(raw, token, timestamp);
  assert.deepEqual(check(fields.toString()), { id: "1234567890123", issued: timestamp, fingerprint: fields.get("hash") });
  assert.equal(check(signed(timestamp - 299).toString()).issued, timestamp - 299);
  for (const raw of [
    signed(timestamp - 300).toString(), signed(timestamp + 6).toString(),
    signed(timestamp, "987654:other_bot").toString(), fields + "&user=" + encodeURIComponent(user),
    fields + "&bad=x%0Ay", signed(timestamp, token, JSON.stringify({ id: "123" })).toString(),
    "a".repeat(8193), "",
  ]) assert.equal(check(raw), null);
  fields.set("user", JSON.stringify({ id: 14 }));
  assert.equal(check(fields.toString()), null);
});

test("link action requires consent and session, and uses the signed Telegram ID", async (t) => {
  const key = "a1".repeat(32);
  t.mock.method(Date, "now", () => timestamp * 1000);
  const previous = [process.env.TELEGRAM_BOT_TOKEN, process.env.HARMONY_TELEGRAM_LINK_SIGNING_KEY];
  t.after(() => ["TELEGRAM_BOT_TOKEN", "HARMONY_TELEGRAM_LINK_SIGNING_KEY"].forEach((name, index) => {
    if (previous[index] === undefined) delete process.env[name];
    else process.env[name] = previous[index];
  }));
  process.env.TELEGRAM_BOT_TOKEN = token;
  process.env.HARMONY_TELEGRAM_LINK_SIGNING_KEY = key;
  let session = {};
  let call;
  const { linkTelegram, unlinkTelegram } = load("app/telegram-actions.ts", {
    "@/lib/supabase/server": { studioSession: async () => session },
    "@/lib/telegram/init-data": init,
  });
  const raw = signed().toString();
  assert.match((await linkTelegram(raw, false)).error, /согласие/);
  assert.match((await linkTelegram(raw, true)).error, /Войдите/);
  session = { userId: "user", db: { rpc: async (...args) => { call = args; return {}; } } };
  assert.match((await linkTelegram(raw + "&user=other", true)).error, /проверить Telegram/);
  assert.equal(call, undefined);
  assert.deepEqual(await linkTelegram(raw, true), {});
  assert.equal(call[0], "link_studio_telegram");
  assert.equal(call[1].p_telegram_id, "1234567890123");
  assert.equal(call[1].p_signature, init.signTelegramLink("user", init.verifyTelegramInitData(raw, token), key));
  assert.deepEqual(await unlinkTelegram(), {});
  assert.deepEqual(call, ["unlink_studio_telegram"]);
});
