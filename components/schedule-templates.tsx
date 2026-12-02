"use client";

import { useEffect, useState, useTransition } from "react";
import { generateScheduleTemplate, listScheduleTemplates, previewScheduleTemplate, saveScheduleTemplate,
  type SchedulePreview, type ScheduleTemplate } from "@/app/schedule-actions";
import { eligibleEmployees, formatDate, formatPrice, type StudioSchedule } from "@/lib/demo";
import { studioDateTime } from "@/lib/supabase/schedule-time";

const weekdays = ["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"];
const statuses: Record<SchedulePreview["status"], string> = {
  ready: "Можно создать", existing: "Уже создано", invalid_time: "Неоднозначное или несуществующее время",
  assignment: "Услуга или назначение недоступны", overlap: "Пересечение у тренера",
};
const formats = { group: "Групповое", individual: "Индивидуальное", pair: "Парное", procedure: "Процедура" };

function TemplateForm({ state, item, today, save }: {
  state: StudioSchedule; item?: ScheduleTemplate; today: string;
  save: (value: Omit<ScheduleTemplate, "id"> & { id?: string }) => void;
}) {
  const [service, setService] = useState(item?.service_id ?? "");
  const employees = eligibleEmployees(state, service);
  return <form className="inline-form" onSubmit={(event) => {
    event.preventDefault();
    const data = new FormData(event.currentTarget);
    save({
      id: item?.id, service_id: service, trainer_id: String(data.get("trainer")),
      weekdays: data.getAll("weekday").map(Number), local_time: String(data.get("time")),
      starts_on: String(data.get("starts")), ends_on: String(data.get("ends")) || null, active: item?.active ?? true,
    });
  }}>
    <label>Услуга<select required value={service} onChange={(event) => setService(event.target.value)}>
      <option value="">Выберите услугу</option>
      {state.services.filter((entry) => (entry.active && entry.kind && entry.maxCapacity) || entry.id === item?.service_id)
        .map((entry) => <option key={entry.id} value={entry.id}>{entry.name.ru}</option>)}
    </select></label>
    <label>Тренер<select key={service} name="trainer" required defaultValue={item?.service_id === service ? item?.trainer_id : ""}>
      <option value="">Выберите тренера</option>
      {item?.service_id === service && !employees.some((employee) => employee.id === item.trainer_id) &&
        <option value={item.trainer_id}>{state.employees.find((entry) => entry.id === item.trainer_id)?.name ?? "Текущий тренер"} (недоступен)</option>}
      {employees.map((employee) => <option key={employee.id} value={employee.id}>{employee.name}</option>)}
    </select></label>
    <fieldset className="basis-full"><legend>Дни недели</legend>
      <div className="flex flex-wrap gap-3">{weekdays.map((day, index) => <label key={day} className="flex! items-center">
        <input type="checkbox" className="min-h-0!" name="weekday" value={index + 1} defaultChecked={item?.weekdays.includes(index + 1)} />{day}
      </label>)}</div>
    </fieldset>
    <label>Местное время<input name="time" type="time" required defaultValue={item?.local_time.slice(0, 5)} /></label>
    <label>Начало действия<input name="starts" type="date" required defaultValue={item?.starts_on ?? today} /></label>
    <label>Конец действия<input name="ends" type="date" defaultValue={item?.ends_on ?? undefined} /></label>
    <button className="button">{item ? "Сохранить шаблон" : "Создать шаблон"}</button>
  </form>;
}

export function ScheduleTemplates({ state, today, refresh }: { state: StudioSchedule; today: string; refresh: () => Promise<void> }) {
  const [templates, setTemplates] = useState<ScheduleTemplate[]>([]);
  const [editing, setEditing] = useState<string>();
  const [template, setTemplate] = useState("");
  const [from, setFrom] = useState(today);
  const [weeks, setWeeks] = useState(1);
  const [preview, setPreview] = useState<SchedulePreview[]>();
  const [selection, setSelection] = useState<Record<string, string>>({});
  const [message, setMessage] = useState("");
  const [pending, start] = useTransition();

  useEffect(() => {
    let current = true;
    listScheduleTemplates().then((result) => {
      if (!current) return;
      if (result.templates) setTemplates(result.templates);
      else setMessage(result.error ?? "Не удалось загрузить шаблоны.");
    }).catch(() => { if (current) setMessage("Не удалось загрузить шаблоны."); });
    return () => { current = false; };
  }, []);

  function resetPreview() { setPreview(undefined); setSelection({}); }
  function run(task: () => Promise<void>) {
    setMessage("");
    start(async () => {
      try { await task(); } catch { setMessage("Нет связи с сервером. Обновите данные перед повторной попыткой."); }
    });
  }
  function persist(value: Omit<ScheduleTemplate, "id"> & { id?: string }) {
    if (!value.weekdays.length) { setMessage("Выберите хотя бы один день недели."); return; }
    run(async () => {
      const result = await saveScheduleTemplate(value);
      if (result.error) { setMessage(result.error); return; }
      const listed = await listScheduleTemplates();
      if (listed.templates) setTemplates(listed.templates);
      if (!value.active && value.id === template) setTemplate("");
      setEditing(undefined);
      resetPreview();
      setMessage(listed.error ?? "Шаблон сохранён.");
    });
  }

  return <details className="card my-4">
    <summary>Шаблоны повторяющегося расписания</summary>
    <fieldset disabled={pending} className="mt-3 min-w-0">
      <TemplateForm key={editing ?? "new"} state={state} item={templates.find(({ id }) => id === editing)} today={today} save={persist} />
      {editing && <button type="button" className="button" onClick={() => setEditing(undefined)}>Закрыть редактирование</button>}
      {templates.length > 0 && <ul className="my-3 grid gap-2">{templates.map((item) => <li key={item.id} className="flex flex-wrap items-center gap-2">
        <span>{state.services.find(({ id }) => id === item.service_id)?.name.ru} · {state.employees.find(({ id }) => id === item.trainer_id)?.name}
          {item.active ? "" : " · отключён"} · {item.weekdays.map((day) => weekdays[day - 1]).join(", ")} · {item.local_time.slice(0, 5)}
          {" · "}{formatDate(item.starts_on, "ru")}{item.ends_on && ` – ${formatDate(item.ends_on, "ru")}`}</span>
        <button type="button" className="button" onClick={() => setEditing(item.id)}>Редактировать</button>
        <button type="button" className="button" onClick={() => persist({ ...item, active: !item.active })}>{item.active ? "Отключить" : "Включить"}</button>
      </li>)}</ul>}
      <form className="inline-form" onSubmit={(event) => {
        event.preventDefault();
        resetPreview();
        run(async () => {
          const result = await previewScheduleTemplate(template, from, weeks);
          if (result.slots) setPreview(result.slots);
          else setMessage(result.error ?? "Не удалось проверить расписание.");
        });
      }}>
        <label>Шаблон<select required value={template} onChange={(event) => { setTemplate(event.target.value); resetPreview(); }}>
          <option value="">Выберите шаблон</option>
          {templates.filter((item) => item.active).map((item) => <option key={item.id} value={item.id}>
            {state.services.find(({ id }) => id === item.service_id)?.name.ru} · {state.employees.find(({ id }) => id === item.trainer_id)?.name} · {item.local_time.slice(0, 5)}
          </option>)}
        </select></label>
        <label>С даты<input type="date" required value={from} onChange={(event) => { setFrom(event.target.value); resetPreview(); }} /></label>
        <label>Недель<select value={weeks} onChange={(event) => { setWeeks(Number(event.target.value)); resetPreview(); }}>
          {[1, 2, 4, 8].map((value) => <option key={value}>{value}</option>)}
        </select></label>
        <button className="button">Предварительный просмотр</button>
      </form>
      {preview && (preview.length ? <div className="grid gap-2">
        <ul className="grid gap-1">{preview.map((slot) => <li key={slot.local_date}>
          <label className="flex! items-center gap-2">
            {slot.status === "ready" && <input type="checkbox" className="min-h-0!" checked={slot.local_date in selection}
              onChange={(event) => {
                const next = { ...selection };
                if (event.target.checked) next[slot.local_date] = slot.revision;
                else delete next[slot.local_date];
                setSelection(next);
              }} />}
            <span>{formatDate(slot.local_date, "ru")}{slot.starts_at && ` · ${studioDateTime(slot.starts_at).time}`}
              {" · "}{statuses[slot.status]}
              {slot.status === "ready" && slot.kind && ` · ${formats[slot.kind]} · ${slot.duration_minutes} мин · ${slot.capacity} мест · отмена за ${slot.free_cancellation_hours} ч`}
              {slot.status === "ready" && slot.price_amount !== null && ` · ${formatPrice(slot.price_amount, "ru", slot.currency)}`}
              {slot.status === "overlap" && slot.class_id && ` · занятие ${slot.class_id}`}</span>
          </label>
        </li>)}</ul>
        <button type="button" className="button justify-self-start" disabled={!Object.keys(selection).length} onClick={() => run(async () => {
          const result = await generateScheduleTemplate(template, from, weeks, selection);
          resetPreview();
          if (result.error) { setMessage(result.error); return; }
          await refresh();
          setMessage(`Создано занятий: ${result.created}.`);
        })}>Создать выбранные ({Object.keys(selection).length})</button>
      </div> : <p>На выбранный период нет занятий по шаблону.</p>)}
    </fieldset>
    {message && <p role="status">{message}</p>}
  </details>;
}
