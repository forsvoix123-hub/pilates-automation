import { setTimeout as sleep } from "node:timers/promises";
import { pathToFileURL } from "node:url";

const commands = {
  start: { text: "Добро пожаловать в HARMONY FAMILY! Здесь можно открыть расписание и личный кабинет студии.", button: "Открыть кабинет" },
  help: { text: "Команды бота:\n/start — приветствие\n/help — помощь\n/schedule — расписание\n/account — личный кабинет", button: "Открыть кабинет" },
  schedule: { text: "Откройте расписание студии.", button: "Открыть расписание", tab: "schedule" },
  account: { text: "Откройте кабинет, чтобы увидеть записи и абонементы.", button: "Открыть кабинет", tab: "account" },
};

function readConfig(env) {
  const token = env.TELEGRAM_BOT_TOKEN?.trim();
  if (!token || !/^\d+:[A-Za-z0-9_-]+$/.test(token)) {
    throw new Error("Set TELEGRAM_BOT_TOKEN to the test bot token.");
  }
  let miniApp;
  try {
    miniApp = new URL(env.TELEGRAM_MINI_APP_URL?.trim());
  } catch {
    throw new Error("Set TELEGRAM_MINI_APP_URL to the HTTPS address ending in /telegram.");
  }
  if (miniApp.protocol !== "https:" || miniApp.pathname !== "/telegram" ||
    miniApp.username || miniApp.password || miniApp.href !== miniApp.origin + "/telegram") {
    throw new Error("Use an HTTPS /telegram address without credentials, parameters or a fragment.");
  }
  return { token, miniApp };
}

function replyFor(update, username, miniApp) {
  const message = update.message;
  if (message?.chat?.type !== "private" || !Number.isSafeInteger(message.chat.id)) return;
  const match = /^\/(start|help|schedule|account)(?:@([A-Za-z0-9_]+))?(?=\s|$)/i.exec(message.text ?? "");
  if (!match || (match[2] && match[2].toLowerCase() !== username.toLowerCase())) return;
  const entry = commands[match[1].toLowerCase()];
  const url = new URL(miniApp);
  if (entry.tab) url.searchParams.set("tab", entry.tab);
  return {
    chat_id: message.chat.id,
    text: entry.text,
    reply_markup: { inline_keyboard: [[{ text: entry.button, web_app: { url: url.href } }]] },
  };
}

async function poll({ token, miniApp }, signal) {
  async function api(method, body) {
    const response = await fetch(`https://api.telegram.org/bot${token}/${method}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      signal: AbortSignal.any([signal, AbortSignal.timeout(40_000)]),
    });
    const result = await response.json();
    if (response.ok && result.ok) return result.result;
    const error = new Error(`Telegram API: ${method} failed (HTTP ${response.status}).`);
    error.status = response.status;
    error.retryAfter = result.parameters?.retry_after;
    throw error;
  }

  const { username } = await api("getMe", {});
  console.log("Telegram polling started. Press Ctrl+C to stop.");
  let offset;
  while (!signal.aborted) {
    try {
      const updates = await api("getUpdates", { offset, timeout: 25, allowed_updates: ["message"] });
      for (const update of updates) {
        const reply = replyFor(update, username, miniApp);
        if (reply) {
          try {
            await api("sendMessage", reply);
          } catch (error) {
            // A stale chat can reject a reply even though other updates are still usable.
            if (error.status !== 400 && error.status !== 403) throw error;
            console.error(error.message);
          }
        }
        offset = update.update_id + 1;
      }
    } catch (error) {
      if (signal.aborted) return;
      if (error.status === 409) throw new Error("Stop the other polling process or check whether a webhook is configured.");
      if (error.status === 401 || error.status === 403) throw error;
      console.warn("Telegram request failed. Retrying.");
      await sleep(Math.max(2, error.retryAfter || 0) * 1000, undefined, { signal });
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const controller = new AbortController();
  process.once("SIGINT", () => controller.abort());
  process.once("SIGTERM", () => controller.abort());
  Promise.resolve().then(() => poll(readConfig(process.env), controller.signal)).catch((error) => {
    if (controller.signal.aborted) return;
    // Never print fetch errors, URLs or response bodies. Telegram API URLs carry the token.
    console.error(error.message.startsWith("Set TELEGRAM_") || error.message.startsWith("Use an HTTPS") ||
      error.message.startsWith("Telegram API: ") || error.message.startsWith("Stop the other")
      ? error.message : "Telegram polling failed. Check connectivity and try again.");
    process.exitCode = 1;
  });
}

export { readConfig, replyFor };
