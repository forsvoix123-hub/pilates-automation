"use client";

import { useState, useTransition } from "react";
import { manageClientInvitation } from "@/app/access-actions";
import type { ClientAccess } from "@/lib/supabase/model";

const labels: Record<ClientAccess["status"], string> = {
  not_invited: "Не приглашён", invited: "Приглашение создано", activated: "Аккаунт активирован",
  expired: "Срок приглашения истёк", revoked: "Приглашение отозвано",
};

export function ClientInvitation({ clientId, contact, access, refresh }: {
  clientId: string; contact: string; access?: ClientAccess; refresh: () => Promise<void>;
}) {
  const [link, setLink] = useState("");
  const [message, setMessage] = useState("");
  const [pending, start] = useTransition();

  function manage(action: "issue" | "revoke" | "email", email?: string) {
    setLink("");
    setMessage("");
    start(async () => {
      try {
        const result = await manageClientInvitation(clientId, action, email);
        if (result.error) { setMessage(result.error); return; }
        if (result.link) setLink(result.link);
        if (action === "revoke") setMessage("Приглашение отозвано.");
        if (action === "email") setMessage("Email сохранён.");
        await refresh();
      } catch {
        setMessage("Нет связи с сервером. Обновите данные перед повторной попыткой.");
      }
    });
  }

  if (!access) return <p>Статус доступа недоступен. Проверьте миграцию приглашений.</p>;

  return <div className="grid gap-2">
    <p>{labels[access.status]}</p>
    {access.status === "invited" && access.expires_at && <p>Действует до {new Intl.DateTimeFormat("ru", {
      dateStyle: "short", timeStyle: "short", timeZone: "Europe/Belgrade",
    }).format(new Date(access.expires_at))}</p>}
    {access.status !== "activated" && <fieldset disabled={pending} className="grid gap-2">
      <div className="flex flex-wrap gap-2">
        {contact && <button className="button" type="button" onClick={() => manage("issue")}>
          {access.status === "not_invited" ? "Создать приглашение" : "Выдать новую ссылку"}
        </button>}
        {access.status === "invited" && <button className="button" type="button" onClick={() => manage("revoke")}>Отозвать</button>}
      </div>
      <details><summary>{contact ? "Изменить email" : "Указать email для приглашения"}</summary>
        <form className="row-form" action={(data) => manage("email", String(data.get("email") ?? ""))}>
          <input key={contact} aria-label="Email клиента" name="email" type="email" maxLength={254} required defaultValue={contact} />
          <button className="button">Сохранить email</button>
        </form>
      </details>
    </fieldset>}
    {link && access.status !== "activated" && <div className="flex flex-wrap items-center gap-2">
      <input readOnly value={link} aria-label="Ссылка-приглашение" onFocus={(event) => event.currentTarget.select()} />
      <button type="button" className="button" onClick={async () => {
        try {
          await navigator.clipboard.writeText(link);
          setMessage("Ссылка скопирована.");
        } catch {
          setMessage("Выделите и скопируйте ссылку из поля.");
        }
      }}>Скопировать для Telegram</button>
    </div>}
    {message && <p role="status">{message}</p>}
  </div>;
}
