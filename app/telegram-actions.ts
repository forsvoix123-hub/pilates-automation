"use server";

import { studioSession } from "@/lib/supabase/server";
import { signTelegramLink, verifyTelegramInitData } from "@/lib/telegram/init-data";

function linkError(code?: string) {
  if (code === "HF036") return "Для безопасности снова войдите с паролем и повторите действие.";
  if (code === "HF037") return "Проверка Telegram истекла или уже использована. Закройте и заново откройте Mini App.";
  if (code === "HF038") return "Telegram или карточка уже привязаны. Сначала проверьте существующую привязку.";
  if (code === "42501") return "Привязка доступна только клиенту с существующей карточкой.";
  return "Не удалось обновить привязку Telegram. Повторите попытку позже.";
}

export async function linkTelegram(initData: unknown, consent: unknown) {
  if (consent !== true) return { error: "Подтвердите согласие на привязку." };
  const session = await studioSession();
  if (!session.db || !session.userId) return { error: "Войдите в кабинет." };
  const token = process.env.TELEGRAM_BOT_TOKEN ?? "";
  const key = process.env.HARMONY_TELEGRAM_LINK_SIGNING_KEY ?? "";
  if (!token || !/^[a-f0-9]{64}$/i.test(key)) return { error: "Привязка Telegram ещё недоступна." };
  const proof = verifyTelegramInitData(initData, token);
  if (!proof) return { error: "Не удалось проверить Telegram. Закройте и заново откройте Mini App из бота." };
  const { error } = await session.db.rpc("link_studio_telegram", {
    p_telegram_id: proof.id, p_issued: proof.issued, p_fingerprint: proof.fingerprint,
    p_signature: signTelegramLink(session.userId, proof, key),
  });
  return error ? { error: linkError(error.code) } : {};
}

export async function unlinkTelegram() {
  const session = await studioSession();
  if (!session.db || !session.userId) return { error: "Войдите в кабинет." };
  const { error } = await session.db.rpc("unlink_studio_telegram");
  return error ? { error: linkError(error.code) } : {};
}
