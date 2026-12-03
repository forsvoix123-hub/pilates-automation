"use client";

import { useState } from "react";
import { linkTelegram, unlinkTelegram } from "@/app/telegram-actions";

export function TelegramLink({ linked, inTelegram, refresh }: {
  linked: boolean | undefined; inTelegram: boolean; refresh: () => Promise<void>;
}) {
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);

  async function change() {
    if (!window.confirm(linked ? "Отвязать Telegram от вашей карточки?"
      : "Привязать Telegram, из которого открыт этот Mini App, к вашей карточке клиента?")) return;
    const telegramWindow = window as Window & { Telegram?: { WebApp?: { initData?: string } } };
    const initData = !linked && telegramWindow.Telegram?.WebApp?.initData;
    if (!linked && !initData) {
      setMessage("Откройте Mini App из Telegram-бота и повторите действие.");
      return;
    }
    setBusy(true);
    setMessage("");
    try {
      const result = linked ? await unlinkTelegram() : await linkTelegram(initData, true);
      if (result.error) {
        setMessage(result.error);
        return;
      }
      await refresh();
      setMessage(linked ? "Telegram отвязан." : "Telegram привязан.");
    } catch {
      setMessage("Не удалось проверить результат. Обновите кабинет перед повторной попыткой.");
    } finally {
      setBusy(false);
    }
  }

  return <div className="mt-4">
    <p>{linked === undefined ? "Статус Telegram недоступен" : linked ? "Telegram привязан" : "Telegram не привязан"}</p>
    {(linked || (linked === false && inTelegram)) &&
      <button className="button mt-2" disabled={busy} onClick={() => void change()}>{linked ? "Отвязать Telegram" : "Привязать Telegram"}</button>}
    {message && <p role="status">{message}</p>}
  </div>;
}
