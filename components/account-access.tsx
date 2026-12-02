"use client";

import { useRef, useState } from "react";
import { useFormStatus } from "react-dom";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { activateInvitation, recoverPassword, requestInvitationCode, requestRecoveryCode } from "@/app/access-actions";

export function AccountAccess({ recovery = false }: { recovery?: boolean }) {
  const token = useRef("");
  const router = useRouter();
  const [email, setEmail] = useState("");
  const [keepPassword, setKeepPassword] = useState(false);
  const [activated, setActivated] = useState(false);
  const [message, setMessage] = useState("");

  async function send(data: FormData) {
    setMessage("");
    if (!recovery) {
      token.current ||= location.hash.slice(1);
      if (location.hash) history.replaceState(null, "", location.pathname);
    }
    try {
      const result = recovery ? await requestRecoveryCode(data) : await requestInvitationCode(token.current, data);
      if (result.email) setEmail(result.email);
      else setMessage(result.error ?? "Повторите попытку.");
    } catch {
      setMessage("Нет связи с сервером. Повторите попытку.");
    }
  }

  async function complete(data: FormData) {
    setMessage("");
    try {
      if (recovery) {
        const result = await recoverPassword(data);
        if (result.recovered) router.replace("/login?recovered=1");
        else setMessage(result.error ?? "Повторите попытку.");
        return;
      }
      const result = await activateInvitation(token.current, data);
      if (result.activated) { token.current = ""; setActivated(true); }
      if (result.error) setMessage(result.error);
    } catch {
      setMessage("Не удалось проверить ответ. Откройте кабинет или повторите попытку.");
    }
  }

  return <main className="frame content"><section className="card max-w-md">
    <h1 className="mb-5 text-4xl">{recovery ? "Восстановление пароля" : "Активация личного кабинета"}</h1>
    {activated ? <div className="grid gap-3">
      <p>Личный кабинет активирован.</p>
      <Link className="contact-link" href="/">Открыть кабинет</Link>
      {message && <Link className="contact-link" href="/recover">Восстановить пароль</Link>}
    </div> : email ? <form action={complete} className="grid gap-3">
      <p>{recovery ? "Если аккаунт существует, на указанный email отправлен код." : "Введите код, который пришёл на ваш email."}</p>
      <input name="email" type="hidden" value={email} />
      <label>Код из письма<input name="code" inputMode="numeric" autoComplete="one-time-code" required /></label>
      {!recovery && <label className="flex! items-center">
        <input type="checkbox" name="keepPassword" className="min-h-0!" checked={keepPassword} onChange={(event) => setKeepPassword(event.target.checked)} />
        У меня уже есть пароль, оставить его
      </label>}
      {!keepPassword && <label>Новый пароль<input type="password" name="password" minLength={8} autoComplete="new-password" required /></label>}
      <Submit label={recovery ? "Сохранить пароль" : "Активировать кабинет"} />
      <button type="button" className="contact-link" onClick={() => { setEmail(""); setMessage(""); }}>Запросить новый код</button>
    </form> : <form action={send} className="grid gap-3">
      <label>{recovery ? "Email" : "Email, указанный администратором"}<input name="email" type="email" autoComplete="email" required /></label>
      <Submit label="Отправить код" />
    </form>}
    {message && <p role="alert" className="mt-3">{message}</p>}
    {!activated && <Link className="contact-link mt-3 inline-block" href="/login">Вернуться ко входу</Link>}
  </section></main>;
}

function Submit({ label }: { label: string }) {
  const { pending } = useFormStatus();
  return <button className="button" disabled={pending}>{pending ? "Обработка…" : label}</button>;
}
