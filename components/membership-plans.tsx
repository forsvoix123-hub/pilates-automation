"use client";

import { useState } from "react";
import { formatPrice } from "@/lib/demo";
import { useStudioData } from "./studio-data";

export function MembershipPlans({ setNotice }: { setNotice: (message: string) => void }) {
  const { state, save } = useStudioData();
  const [editing, setEditing] = useState<string>();
  const plan = state.membershipPlans.find((item) => item.id === editing);

  return <>
    <form className="inline-form" key={plan?.id ?? "new"} onSubmit={async (event) => {
      event.preventDefault();
      const form = event.currentTarget;
      const data = new FormData(form);
      setNotice("");
      const saved = await save({
        type: "membership-plan", id: plan?.id, active: data.get("active") === "on",
        terms: {
          name: String(data.get("name")).trim(), price_rsd: Number(data.get("price")),
          total_sessions: Number(data.get("total")), validity_days: Number(data.get("validity")),
          freeze_days: Number(data.get("freeze")), service_ids: data.getAll("services").map(String),
        },
      });
      if (saved) {
        setEditing(undefined);
        if (!plan) form.reset();
        setNotice(plan ? "Тариф обновлён." : "Тариф добавлен.");
      }
    }}>
      <label>Название<input name="name" required defaultValue={plan?.name} /></label>
      <label>Цена, RSD<input name="price" type="number" min="0" step="0.01" required defaultValue={plan?.price_rsd} /></label>
      <p>Для парного тарифа укажите полную цену за двоих.</p>
      <label>Количество занятий<input name="total" type="number" min="1" required defaultValue={plan?.total_sessions} /></label>
      <label>Срок действия, дней<input name="validity" type="number" min="1" required defaultValue={plan?.validity_days} /></label>
      <label>Лимит заморозки, дней<input name="freeze" type="number" min="0" required defaultValue={plan?.freeze_days} /></label>
      <label className="flex! items-center"><input name="active" type="checkbox" className="min-h-0!" defaultChecked={plan?.active ?? true} />Активен</label>
      <fieldset className="basis-full grid gap-1">
        <legend>Разрешённые услуги</legend>
        {state.services.map((service) => (
          <label className="flex! items-center" key={service.id}>
            <input name="services" type="checkbox" value={service.id} className="min-h-0!" defaultChecked={plan?.service_ids.includes(service.id)} />
            {service.name.ru}
          </label>
        ))}
        <p>Можно сохранить тариф без услуг и настроить связи позже. Для выдачи нужны разрешённые услуги выбранного направления.</p>
      </fieldset>
      <button className="button">{plan ? "Сохранить тариф" : "Добавить тариф"}</button>
      {plan && <button className="button" type="button" onClick={() => setEditing(undefined)}>Закрыть редактирование</button>}
    </form>

    {state.membershipPlans.length > 0 && <div className="table-wrap">
      <table>
        <thead><tr>{["Тариф", "Цена", "Занятий", "Срок", "Заморозка", "Услуги", "Статус", "Действия"].map((label) => <th scope="col" key={label}>{label}</th>)}</tr></thead>
        <tbody>
          {state.membershipPlans.map((item) => <tr key={item.id}>
            <td>{item.name}</td><td>{formatPrice(item.price_rsd, "ru")}</td><td>{item.total_sessions}</td>
            <td>{item.validity_days} дн.</td><td>{item.freeze_days} дн.</td>
            <td>{state.services.filter((service) => item.service_ids.includes(service.id)).map((service) => service.name.ru).join(", ") || "Не выбраны"}</td>
            <td>{item.active ? "Активен" : "Неактивен"}</td>
            <td><button className="button" onClick={() => { setEditing(item.id); setNotice(""); }}>Редактировать</button></td>
          </tr>)}
        </tbody>
      </table>
    </div>}
  </>;
}
