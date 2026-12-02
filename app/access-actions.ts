"use server";

import { serverClient, studioSession } from "@/lib/supabase/server";

function invitationOrigin() {
  const configured = process.env.HARMONY_APP_ORIGIN ??
    (process.env.NODE_ENV === "development" ? "http://localhost:3000" : "");
  try {
    const url = new URL(configured);
    const local = process.env.NODE_ENV === "development" &&
      url.protocol === "http:" && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
    if ((!local && url.protocol !== "https:") || url.username || url.password ||
        url.pathname !== "/" || url.search || url.hash) return undefined;
    return url.origin;
  } catch {
    return undefined;
  }
}

function invitationError(code?: string) {
  if (code === "HF026") return "Обнаружен конфликт карточки или аккаунта. Требуется ручная проверка администратором.";
  if (code === "HF027") return "Укажите корректный email клиента.";
  if (code === "HF028") return "Приглашение недействительно, отозвано или уже использовано. Обратитесь к администратору.";
  if (code === "HF029") return "Требуется новый код, отправленный на email из приглашения.";
  if (code === "42501") return "Действие недоступно для этого аккаунта.";
  if (code === "PGRST202") return "Функция приглашений ещё недоступна. Проверьте миграцию Supabase.";
  return "Не удалось выполнить действие. Повторите попытку.";
}

export async function manageClientInvitation(clientId: string, action: "issue" | "revoke" | "email", email?: string) {
  const origin = action === "issue" ? invitationOrigin() : undefined;
  if (action === "issue" && !origin) return { error: "Настройте HARMONY_APP_ORIGIN для ссылок-приглашений." };
  const session = await studioSession();
  if (!session.db || !session.userId) return { error: "Войдите в CRM снова." };
  const { data, error } = await session.db.rpc("manage_studio_client_invitation", {
    p_client_id: clientId, p_action: action, p_email: email ?? null,
  });
  if (error) return { error: invitationError(error.code) };
  if (action !== "issue") return {};
  const issued = (data as { token: string; expires_at: string }[] | null)?.[0];
  if (!issued || !origin) return { error: "Ссылка не получена. Выпустите новое приглашение." };
  return { link: `${origin}/invite#${issued.token}`, expiresAt: issued.expires_at };
}

function emailFrom(form: FormData) {
  const email = String(form.get("email") ?? "").trim().toLowerCase();
  return email.length <= 254 && /^[^\s@]+@[^\s@]+$/.test(email) ? email : "";
}

function codeFrom(form: FormData) {
  const code = String(form.get("code") ?? "").trim();
  return /^\d{6,10}$/.test(code) ? code : "";
}

function validPassword(password: string) {
  return password.length >= 8 && new TextEncoder().encode(password).length <= 72;
}

export async function requestInvitationCode(token: string, form: FormData) {
  const email = emailFrom(form);
  if (!email || !/^[0-9a-f]{64}$/.test(token)) return { error: "Проверьте ссылку и email из карточки клиента." };
  const db = await serverClient();
  if (!db) return { error: "Почта временно недоступна. Попробуйте позже." };
  const { data, error } = await db.rpc("check_studio_client_invitation", { p_token: token, p_email: email });
  if (error) return { error: invitationError(error.code) };
  if (data !== true) return { error: "Проверьте ссылку и email из карточки клиента. При необходимости запросите новую ссылку." };
  const { error: otpError } = await db.auth.signInWithOtp({ email });
  if (otpError) return { error: "Не удалось отправить код. Проверьте почту или повторите попытку позже." };
  return { email };
}

export async function activateInvitation(token: string, form: FormData) {
  const email = emailFrom(form);
  const code = codeFrom(form);
  const password = String(form.get("password") ?? "");
  if (!email || !code || !/^[0-9a-f]{64}$/.test(token)) return { error: "Проверьте ссылку, email и код из письма." };
  if (form.get("keepPassword") !== "on" && !validPassword(password)) {
    return { error: "Введите новый пароль от 8 символов и не более 72 байт." };
  }
  const db = await serverClient();
  if (!db) return { error: "Активация временно недоступна." };
  const { data: available, error: checkError } = await db.rpc("check_studio_client_invitation", { p_token: token, p_email: email });
  if (checkError) return { error: invitationError(checkError.code) };
  if (available !== true) return { error: invitationError("HF028") };
  const { data: verified, error: otpError } = await db.auth.verifyOtp({ email, token: code, type: "email" });
  if (otpError || !verified.session) return { error: "Код недействителен или истёк. Запросите новый код." };
  const { error: linkError } = await db.rpc("redeem_studio_client_invitation", { p_token: token });
  if (linkError) {
    await db.auth.signOut({ scope: "local" });
    return { error: invitationError(linkError.code) };
  }
  if (form.get("keepPassword") !== "on") {
    const { error } = await db.auth.updateUser({ password });
    if (error) return { activated: true, error: "Кабинет активирован. Пароль не удалось установить. Воспользуйтесь восстановлением пароля." };
  }
  return { activated: true };
}

export async function requestRecoveryCode(form: FormData) {
  const email = emailFrom(form);
  if (!email) return { error: "Введите корректный email." };
  const db = await serverClient();
  if (!db) return { error: "Восстановление временно недоступно." };
  // Keep the same result for unknown addresses and Auth rate limits.
  await db.auth.resetPasswordForEmail(email);
  return { email };
}

export async function recoverPassword(form: FormData) {
  const email = emailFrom(form);
  const code = codeFrom(form);
  const password = String(form.get("password") ?? "");
  if (!email || !code || !validPassword(password)) return { error: "Проверьте email, код и новый пароль." };
  const db = await serverClient();
  if (!db) return { error: "Восстановление временно недоступно." };
  const { data, error: otpError } = await db.auth.verifyOtp({ email, token: code, type: "recovery" });
  if (otpError || !data.session) return { error: "Код недействителен или истёк. Запросите новый код." };
  const { error } = await db.auth.updateUser({ password });
  await db.auth.signOut({ scope: "local" });
  if (error) return { error: "Не удалось сохранить пароль. Запросите новый код и выберите другой пароль." };
  return { recovered: true };
}
