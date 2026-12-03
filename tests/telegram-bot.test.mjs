import assert from "node:assert/strict";
import { test } from "node:test";
import { readConfig, replyFor } from "../scripts/telegram-bot.mjs";

const env = {
  TELEGRAM_BOT_TOKEN: "123:synthetic_test_token",
  TELEGRAM_MINI_APP_URL: "https://studio.example/telegram",
};

test("polling config requires a token and a clean HTTPS Mini App URL without exposing input", () => {
  assert.equal(readConfig(env).miniApp.href, env.TELEGRAM_MINI_APP_URL);
  assert.throws(() => readConfig({ ...env, TELEGRAM_BOT_TOKEN: "bad-token" }), /Set TELEGRAM_BOT_TOKEN/);
  for (const url of [
    "http://studio.example/telegram", "https://studio.example/admin",
    "https://studio.example/telegram?secret=private", "https://user:private@studio.example/telegram",
    "https://studio.example/telegram#private",
  ]) {
    assert.throws(() => readConfig({ ...env, TELEGRAM_MINI_APP_URL: url }),
      (error) => !error.message.includes("private") && !error.message.includes(env.TELEGRAM_BOT_TOKEN));
  }
});

test("private bot commands open the expected Mini App section", () => {
  for (const [command, tab] of [["/start demo", ""], ["/help", ""], ["/schedule@StudioBot", "?tab=schedule"], ["/account", "?tab=account"]]) {
    const reply = replyFor({ message: { text: command, chat: { type: "private", id: 42 } } }, "studiobot", env.TELEGRAM_MINI_APP_URL);
    assert.equal(reply.chat_id, 42);
    assert.ok(reply.text);
    assert.equal(reply.reply_markup.inline_keyboard[0][0].web_app.url, env.TELEGRAM_MINI_APP_URL + tab);
  }
  for (const [text, type] of [["/start", "group"], ["/start@other_bot", "private"], ["/accounting", "private"]]) {
    assert.equal(replyFor({ message: { text, chat: { type, id: 42 } } }, "studiobot", env.TELEGRAM_MINI_APP_URL), undefined);
  }
});
