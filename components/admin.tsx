"use client";

import { useState, type FormEvent, type ReactNode } from "react";
import Link from "next/link";
import { availableSlots, bookingDisplayStatus, classHasEnded, classHasStarted, eligibleEmployees, formatDate, formatPrice, freeCancellationUntil, hasBookingSpace, seatsTaken, slotBookingPolicy, type StudioSchedule, type Direction, type Service, type SessionKind, type Slot } from "@/lib/demo";
import { logout } from "@/app/auth-actions";
import { scheduleCalendarRange, studioDateTime } from "@/lib/supabase/schedule-time";
import { saveClassEdit, type ClassEdit } from "@/app/schedule-actions";
import { bookingMembershipText, matchingMemberships, type Membership } from "@/lib/supabase/model";
import { useStudioData, useVisibleStudioRefresh } from "./studio-data";
import { ScheduleTemplates } from "./schedule-templates";
import { directions, Employees } from "./employees";
import { MembershipPlans } from "./membership-plans";
import { ClientInvitation } from "./client-invitation";

const sections = ["Обзор", "Клиенты", "Сотрудники", "Расписание", "Услуги", "Записи", "Абонементы", "Тарифы"] as const;
type Section = (typeof sections)[number];
const kinds = { group: "Групповое", individual: "Индивидуальное", pair: "Парное", procedure: "Процедура" };
const serviceLocales = { ru: "Русский", en: "Английский", sr: "Сербский" } as const;

function KindOptions() {
  return Object.entries(kinds).map(([value, label]) => <option key={value} value={value}>{label}</option>);
}

function ServiceForm({ item, onSave }: { item?: Service; onSave: (item: Service) => Promise<boolean> }) {
  const [kind, setKind] = useState<SessionKind | "">(item ? item.kind ?? "" : "group");
  return <form className="inline-form" onSubmit={async (event) => {
    event.preventDefault();
    const form = event.currentTarget;
    const data = new FormData(form);
    const price = String(data.get("price") ?? "").trim();
    if (!kind) return;
    const saved = await onSave({
      id: item?.id ?? "", direction: item?.direction ?? String(data.get("direction")) as Direction,
      name: { ru: String(data.get("name-ru")).trim(), en: String(data.get("name-en")).trim(), sr: String(data.get("name-sr")).trim() },
      description: { ru: String(data.get("description-ru")), en: String(data.get("description-en")), sr: String(data.get("description-sr")) },
      duration: Number(data.get("duration")), price: price === "" ? null : Number(price), currency: item?.currency ?? "RSD",
      kind, maxCapacity: kind === "pair" ? 2 : kind === "individual" ? 1 : Number(data.get("maxCapacity")),
      bookingPolicy: kind === "group" && data.get("bookingPolicy") === "membership_auto" ? "membership_auto" : "manual",
      freeCancellationHours: Number(data.get("freeCancellationHours")), color: String(data.get("color")), active: data.has("active"),
      adminOnly: data.has("adminOnly"),
    });
    if (saved && !item) { form.reset(); setKind("group"); }
  }}>
    {item ? <p>{directions[item.direction]}</p> : <label>Направление<select name="direction">
      <option value="pilates">{directions.pilates}</option><option value="beauty">{directions.beauty}</option>
    </select></label>}
    {(Object.keys(serviceLocales) as (keyof typeof serviceLocales)[]).map((locale) => <div key={locale} className="grid gap-2">
      <label>Название · {serviceLocales[locale]}<input required name={`name-${locale}`} defaultValue={item?.name[locale]} /></label>
      <label>Описание · {serviceLocales[locale]}<input name={`description-${locale}`} defaultValue={item?.description[locale]} /></label>
    </div>)}
    <label>Формат<select required value={kind} onChange={(event) => setKind(event.target.value as SessionKind)}>
      <option value="">Выберите формат</option><KindOptions />
    </select></label>
    {kind === "individual" || kind === "pair" ? <p>Мест: {kind === "pair" ? 2 : 1}</p>
      : <label>Максимум мест<input name="maxCapacity" required type="number" min="1" defaultValue={item?.maxCapacity ?? 1} /></label>}
    <label>Длительность, мин<input name="duration" required type="number" min="1" defaultValue={item?.duration ?? 50} /></label>
    <label>{kind === "pair" ? "Цена за пару" : "Цена за участника"}, {item?.currency ?? "RSD"}<input name="price" type="number" min="0" step="0.01" defaultValue={item?.price ?? undefined} placeholder="Не указана" /></label>
    {kind === "group" ? <label>Подтверждение<select name="bookingPolicy" defaultValue={item?.bookingPolicy ?? "membership_auto"}>
      <option value="membership_auto">Автоматически с подходящим абонементом</option><option value="manual">Вручную</option>
    </select></label> : <p>Подтверждение вручную</p>}
    <label>Бесплатная отмена, часов<input name="freeCancellationHours" required type="number" min="0" defaultValue={item?.freeCancellationHours ?? 6} /></label>
    <label>Цвет в расписании<input name="color" type="color" defaultValue={item?.color ?? "#76917d"} /></label>
    <label><input type="checkbox" name="active" defaultChecked={item?.active ?? true} /> Услуга активна</label>
    <label><input type="checkbox" name="adminOnly" defaultChecked={item?.adminOnly ?? false} /> Запись только через администратора</label>
    {kind === "procedure" && <p>Для прессотерапии доступна только запись через администратора.</p>}
    <button className="button">{item ? "Сохранить услугу" : "Создать услугу"}</button>
  </form>;
}
const bookingStatuses = {
  pending: "Ожидает подтверждения", confirmed: "Подтверждена", attended: "Посещение отмечено",
  cancelled: "Запись отменена", rejected: "Заявка отклонена", clientCancelled: "Клиент отменил запись",
  adminCancelled: "Администратор отменил запись", classCancelled: "Занятие отменено",
  no_show: "Неявка", lateCancelled: "Поздняя отмена",
};

function Table({ headers, children }: { headers: string[]; children: ReactNode }) {
  return <div className="table-wrap"><table><thead><tr>{headers.map((label) => <th scope="col" key={label}>{label}</th>)}</tr></thead><tbody>{children}</tbody></table></div>;
}

function MembershipPeriodFields({ membership, automatic = false }: { membership?: Membership; automatic?: boolean }) {
  return <>
    <label>Направление<select name="direction" required defaultValue={membership ? membership.direction ?? "" : "pilates"}>
      <option value="">Выберите направление</option>
      <option value="pilates">{directions.pilates}</option>
      <option value="beauty">{directions.beauty}</option>
    </select></label>
    {automatic || membership?.autoActivation
      ? <p>{membership?.startsOn && membership.expiresOn
        ? `С ${formatDate(membership.startsOn, "ru")} до ${formatDate(membership.expiresOn, "ru")} включительно`
        : "Ожидает активации при первом посещении или поздней отмене со списанием."}</p>
      : <>
        <label>Дата начала<input required name="startsOn" type="date" defaultValue={membership?.startsOn ?? undefined} /></label>
        <label>Дата окончания<input required name="expiresOn" type="date" defaultValue={membership?.expiresOn ?? undefined} /></label>
      </>}
  </>;
}

function membershipPeriod(data: FormData) {
  return {
    direction: String(data.get("direction")) as Direction,
    startsOn: data.get("startsOn")?.toString() ?? null, expiresOn: data.get("expiresOn")?.toString() ?? null,
  };
}

function SlotForm({ slot, state, onSave, onClose }: { slot?: Slot; state: StudioSchedule; onSave: (slot: Slot) => Promise<boolean>; onClose: () => void }) {
  const [kind, setKind] = useState<SessionKind>(slot?.kind ?? "group");
  const [direction, setDirection] = useState<Direction>(state.services.find((service) => service.id === slot?.service)?.direction ?? "pilates");
  const [service, setService] = useState(slot?.service ?? "");
  const [employeeId, setEmployeeId] = useState(slot?.employeeId ?? "");
  const employees = eligibleEmployees(state, service);
  const selectedService = state.services.find((item) => item.id === service);
  const originalTerms = slot && slot.service === service && slot.kind === kind;
  const maxCapacity = originalTerms ? slot.maxCapacity : selectedService?.maxCapacity;
  const previousAssignment = slot?.service === service && slot?.employeeId && !employees.some((employee) => employee.id === slot.employeeId);
  return (
    <form className="inline-form" onSubmit={async (event) => {
      event.preventDefault();
      const form = event.currentTarget;
      const data = new FormData(form);
      const saved = await onSave({
        id: slot?.id ?? crypto.randomUUID(), service,
        date: String(data.get("date")), time: String(data.get("time")),
        specialist: "", employeeId, kind,
        capacity: kind === "individual" ? 1 : kind === "pair" ? 2 : Number(data.get("capacity")),
      });
      if (saved && !slot) {
        form.reset();
        setKind("group");
        setDirection("pilates");
        setService("");
        setEmployeeId("");
      }
    }}>
      <label>Направление<select value={direction} onChange={(event) => {
        setDirection(event.target.value as Direction); setService(""); setEmployeeId("");
      }}><option value="pilates">{directions.pilates}</option><option value="beauty">{directions.beauty}</option></select></label>
      <label>Услуга<select required value={service} onChange={(event) => {
        const next = event.target.value;
        setService(next); setEmployeeId("");
        setKind(next === slot?.service ? slot.kind : state.services.find((item) => item.id === next)?.kind ?? "group");
      }}>
        <option value="">Выберите услугу</option>
        {state.services.filter((item) => item.direction === direction && (item.active || item.id === slot?.service)).map((item) => <option key={item.id} value={item.id}>{item.name.ru}</option>)}
      </select></label>
      <label>Формат<select value={kind} disabled={Boolean(selectedService?.kind)} onChange={(event) => setKind(event.target.value as SessionKind)}><KindOptions /></select></label>
      <label>Дата занятия<input required name="date" type="date" max="9999-12-31" defaultValue={slot?.date ?? studioDateTime(new Date()).date} /></label>
      <label>Время<input required name="time" type="time" defaultValue={slot?.time} /></label>
      <label>Тренер / специалист<select required value={employeeId} onChange={(event) => setEmployeeId(event.target.value)} disabled={!service}>
        <option value="">Выберите сотрудника</option>
        {previousAssignment && <option value={slot.employeeId}>{slot.specialist} (текущее назначение)</option>}
        {employees.map((employee) => <option key={employee.id} value={employee.id}>{employee.name}</option>)}
      </select></label>
      {(kind === "group" || kind === "procedure") && <label>Мест<input key={`${service}:${kind}`} required name="capacity" type="number" min="1" max={maxCapacity ?? undefined} defaultValue={originalTerms ? slot.capacity : maxCapacity ?? 1} /></label>}
      <button className="button" disabled={!service || (!employees.length && !previousAssignment)}>{slot ? "Сохранить занятие" : "Добавить занятие"}</button>
      {slot && <button type="button" className="button" onClick={onClose}>Закрыть редактирование</button>}
      {service && !employees.length && !previousAssignment && <p className="basis-full">Для этой услуги нет активных сотрудников. Назначьте услугу сотруднику в разделе «Сотрудники».</p>}
    </form>
  );
}

export function Admin() {
  const [section, setSection] = useState<Section>("Обзор");
  const [notice, setNotice] = useState("");
  const [editing, setEditing] = useState<string>();
  const [formVersion, setFormVersion] = useState(0);
  const [participantsSlot, setParticipantsSlot] = useState("");
  const [bookingSlotId, setBookingSlotId] = useState("");
  const [calendarView, setCalendarView] = useState<"day" | "week">("week");
  const [calendarDate, setCalendarDate] = useState("");
  const [calendarTrainer, setCalendarTrainer] = useState("");
  const [calendarService, setCalendarService] = useState("");
  const [calendarKind, setCalendarKind] = useState("");
  const [review, setReview] = useState<{ slot: Slot; affected: NonNullable<ClassEdit["affected"]>; revision: string }>();
  const [savingMove, setSavingMove] = useState(false);
  const [issuePlanId, setIssuePlanId] = useState("");
  const { state, save: persist, busy, refreshing, refresh } = useStudioData();
  useVisibleStudioRefresh(section === "Записи" || section === "Абонементы" || section === "Клиенты", refresh);
  const calendar = scheduleCalendarRange(calendarDate || state.today, calendarView);
  const calendarSlots = state.slots.filter((slot) => slot.date >= calendar.first && slot.date <= calendar.last &&
    (!calendarTrainer || slot.employeeId === calendarTrainer) &&
    (!calendarService || slot.service === calendarService) && (!calendarKind || slot.kind === calendarKind));
  const editingSlot = state.slots.find((slot) => slot.id === editing && !slot.cancelled);
  const bookable = availableSlots(state);
  const bookingSlot = bookable.find((slot) => slot.id === bookingSlotId);
  const serviceName = (id: string) => state.services.find((service) => service.id === id)?.name.ru;
  const visibleBookings = participantsSlot ? state.bookings.filter((booking) => booking.slot === participantsSlot) : state.bookings;
  const issuePlans = state.membershipPlans.filter((plan) => plan.active && plan.service_ids.length > 0);
  const issuePlan = issuePlans.find((plan) => plan.id === issuePlanId);

  function save(event: FormEvent<HTMLFormElement>, action: (data: FormData, form: HTMLFormElement) => void) {
    event.preventDefault();
    setNotice("");
    action(new FormData(event.currentTarget), event.currentTarget);
  }

  async function editClass(slot: Slot, acknowledgement?: string) {
    setNotice("");
    setReview(undefined);
    setSavingMove(true);
    try {
      const response = await saveClassEdit(slot, acknowledgement);
      const result = response.result;
      if (result?.affected && result.revision) {
        setReview({ slot, affected: result.affected, revision: result.revision });
        return false;
      }
      if (!result?.saved) { setNotice(response.error ?? "Не удалось сохранить занятие."); return false; }
      await refresh();
      setNotice("Занятие обновлено. Уведомите клиентов вручную, если оно было перенесено.");
      setEditing(undefined);
      return true;
    } catch {
      setNotice("Ответ сервера не получен. Обновите расписание перед повторной попыткой.");
      return false;
    } finally {
      setSavingMove(false);
    }
  }

  async function createBooking(data: FormData) {
    const client = String(data.get("client"));
    const slot = String(data.get("slot"));
    const guestNote = String(data.get("guestNote") ?? "").trim();
    if (await persist({ type: "booking", client, slot, ...(guestNote ? { guestNote } : {}) })) {
      setBookingSlotId("");
      setNotice("Запись добавлена.");
    }
  }

  return (
    <div className="admin-shell">
      <aside className="sidebar">
        <Link className="wordmark" href="/">HARMONY <span>FAMILY</span></Link>
        <nav aria-label="Разделы CRM">
          {sections.map((item) => <button key={item} aria-current={section === item ? "page" : undefined} onClick={() => {
            setSection(item); setParticipantsSlot(""); setNotice("");
            if (item === "Записи") void refresh();
          }}>{item}</button>)}
        </nav>
        <Link className="studio-link" href="/">Сайт студии</Link>
        <form action={logout}><button>Выйти</button></form>
      </aside>
      <main className="admin-main">
        <header className="admin-header"><div><p>Управление студией</p><h1>{section}</h1></div><span className="demo-label">Тестовые данные</span></header>
        <fieldset disabled={busy} className="min-w-0">
        {section === "Обзор" && (
          <>
            <div className="grid gap-4 sm:grid-cols-3">
              {[["Клиенты", state.clients.length], ["Записи", state.slots.reduce((total, slot) => total + seatsTaken(state, slot), 0)], ["Абонементы с остатком", state.memberships.filter((item) => item.remaining > 0).length]].map(([label, count]) => <article className="card metric" key={label}><p>{label}</p><strong>{count}</strong></article>)}
            </div>
            <h2 className="admin-subheading">Расписание студии</h2>
            <Table headers={["Услуга", "Дата и время", "Специалист", "Занято"]}>
              {state.slots.filter((slot) => !slot.cancelled).map((slot) => <tr key={slot.id}><td>{serviceName(slot.service)}</td><td>{formatDate(slot.date, "ru")} · {slot.time}</td><td>{slot.specialist}</td><td>{seatsTaken(state, slot)} / {slot.capacity}</td></tr>)}
            </Table>
          </>
        )}
        {section === "Клиенты" && (
          <>
            <form className="inline-form" onSubmit={(event) => save(event, async (data, form) => {
              const name = String(data.get("name")).trim();
              const contact = String(data.get("contact")).trim();
              if (!name) { setNotice("Укажите имя клиента."); return; }
              if (await persist({ type: "client", name, email: contact })) {
                setNotice("Клиент добавлен.");
                form.reset();
              }
            })}>
              <label>Имя<input required name="name" /></label>
              <label>Email (необязательно)<input name="contact" type="email" maxLength={254} /></label>
              <button className="button">Добавить клиента</button>
            </form>
            <Table headers={["Клиент", "Email", "Доступ к кабинету", "Telegram"]}>{state.clients.map((client) =>
              <tr key={client.id}><td>{client.name}</td><td>{client.contact}</td><td><ClientInvitation clientId={client.id}
                contact={client.contact} access={state.clientAccess?.find((item) => item.client_id === client.id)} refresh={refresh} /></td>
                <td>{state.telegramStatus ? state.telegramStatus.find((item) => item.client_id === client.id)?.linked ? "Привязан" : "Не привязан" : "Статус недоступен"}</td></tr>)}</Table>
          </>
        )}
        {section === "Сотрудники" && <Employees state={state} setNotice={setNotice} />}
        {section === "Расписание" && (
          <>
            <form className="inline-form" onSubmit={(event) => save(event, async (data) => {
              if (await persist({ type: "cancellation-settings", hours: Number(data.get("hours")) })) setNotice("Срок бесплатной отмены сохранён.");
            })}>
              <label>Бесплатная отмена для новых занятий без настройки услуги, часов
                <input key={state.freeCancellationHours} name="hours" required type="number" min="0" step="1" defaultValue={state.freeCancellationHours} />
              </label>
              <button className="button">Сохранить срок</button>
            </form>
            <ScheduleTemplates state={state} today={state.today} refresh={refresh} />
            <fieldset disabled={savingMove}>
            <SlotForm key={editingSlot?.id ?? formVersion} slot={editingSlot} state={state} onClose={() => { setEditing(undefined); setReview(undefined); }} onSave={async (slot) => {
              if (editingSlot) return editClass(slot);
              const saved = await persist({ type: "class", slot });
              if (saved) {
                setNotice("Занятие добавлено.");
                setEditing(undefined);
              }
              return saved;
            }} />
            {review && <section className="card mb-4" aria-label="Подтверждение переноса">
              <p>Перенос на {formatDate(review.slot.date, "ru")} в {review.slot.time}. Записи следующих клиентов сохранятся:</p>
              <ul className="my-2 list-inside list-disc">{review.affected.map((booking) => <li key={booking.id}>{booking.name} · {bookingStatuses[booking.status]}</li>)}</ul>
              <p>После переноса уведомите клиентов вручную.</p>
              <button type="button" className="button mr-2" onClick={() => void editClass(review.slot, review.revision)}>Подтвердить перенос</button>
              <button type="button" className="button" onClick={() => setReview(undefined)}>Отказаться от переноса</button>
            </section>}
            </fieldset>
            <div className="inline-form">
              <label>Период<select value={calendarView} onChange={(event) => setCalendarView(event.target.value === "day" ? "day" : "week")}>
                <option value="day">День</option><option value="week">Неделя</option>
              </select></label>
              <label>Дата<input type="date" value={calendarDate || state.today} onChange={(event) => setCalendarDate(event.target.value)} /></label>
              <label>Тренер<select value={calendarTrainer} onChange={(event) => setCalendarTrainer(event.target.value)}>
                <option value="">Все тренеры</option>{state.employees.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
              </select></label>
              <label>Услуга<select value={calendarService} onChange={(event) => setCalendarService(event.target.value)}>
                <option value="">Все услуги</option>{state.services.map((item) => <option key={item.id} value={item.id}>{item.name.ru}</option>)}
              </select></label>
              <label>Формат<select value={calendarKind} onChange={(event) => setCalendarKind(event.target.value)}>
                <option value="">Все форматы</option><KindOptions />
              </select></label>
            </div>
            <p>{formatDate(calendar.first, "ru")}{calendar.first !== calendar.last && ` — ${formatDate(calendar.last, "ru")}`}</p>
            <Table headers={["Услуга", "Дата и время", "Специалист", "Формат", "Занято", "Действия"]}>
              {calendarSlots.map((slot) => <tr key={slot.id}>
                <td>{slot.color && <span aria-hidden="true" className="mr-2 inline-block size-3 rounded-full" style={{ backgroundColor: slot.color }} />}{serviceName(slot.service)}</td><td>{formatDate(slot.date, "ru")} · {slot.time}</td><td>{slot.specialist}</td>
                <td>{kinds[slot.kind]}</td><td>{slot.legacyPairPrice ? "Закрыта для новых заявок · старая цена"
                  : slot.kind === "pair" ? hasBookingSpace(state, slot) ? "Свободна" : "Занята" : `${seatsTaken(state, slot)} / ${slot.capacity}`}</td>
                <td><div className="flex flex-wrap gap-2">
                <button className="button" onClick={() => {
                  setParticipantsSlot(slot.id); setSection("Записи"); setNotice("");
                  void refresh();
                }}>Участники</button>
                {slot.cancelled ? <div className="flex flex-wrap items-center gap-2">
                  <span>Отменено</span><button className="button" onClick={async () => {
                    setNotice("");
                    if (await persist({ type: "class-status", id: slot.id, cancelled: false })) setNotice("Занятие восстановлено. Прежние записи остаются отменёнными.");
                  }}>Восстановить занятие</button>
                </div> : <div className="flex flex-wrap gap-2">
                  <button className="button" onClick={() => { setEditing(slot.id); setReview(undefined); setNotice(""); }}>Редактировать</button>
                  <button className="button" onClick={async () => {
                    if (!window.confirm("Отменить занятие и вернуть ранее списанные занятия на абонементы?")) return;
                    setNotice("");
                    const saved = await persist({ type: "class-status", id: slot.id, cancelled: true });
                    if (saved && editing === slot.id) setEditing(undefined);
                    if (saved) setNotice("Занятие отменено. Резервы освобождены, списанные занятия возвращены.");
                  }}>Отменить занятие</button>
                </div>}
                </div></td>
              </tr>)}
            </Table>
            {calendarSlots.length === 0 && <p className="mt-4">Занятий по выбранным фильтрам нет.</p>}
          </>
        )}
        {section === "Услуги" && (
          <>
            <p>Назначения сотрудников меняются в разделе «Сотрудники», доступность по тарифам — в разделе «Тарифы».</p>
            <details className="my-4"><summary>Добавить услугу</summary><ServiceForm onSave={async (service) => {
              const saved = await persist({ type: "service", service, editing: false });
              if (saved) setNotice("Услуга создана.");
              return saved;
            }} /></details>
            <Table headers={["Услуга", "Формат", "Настройки"]}>
              {state.services.map((service) => <tr key={service.id}><td>{service.name.ru}{!service.active && <p>Отключена</p>}</td>
                <td>{service.kind ? kinds[service.kind] : "Не задан"}<p>{service.price === null ? "Цена не указана" : formatPrice(service.price, "ru", service.currency)} · {service.duration} мин</p></td>
                <td><button className="button" type="button" onClick={async () => {
                  setNotice("");
                  if (await persist({ type: "service-status", id: service.id, active: !service.active })) {
                    setNotice(service.active ? "Услуга отключена. Существующие записи сохранены." : "Услуга включена.");
                  }
                }}>{service.active ? "Отключить" : "Включить"}</button>
                <details><summary>Редактировать</summary><ServiceForm key={String(service.active)} item={service} onSave={async (updated) => {
                  const saved = await persist({ type: "service", service: updated, editing: true });
                  if (saved) setNotice("Настройки услуги сохранены.");
                  return saved;
                }} /></details></td></tr>)}
            </Table>
          </>
        )}
        {section === "Записи" && (
          <>
            {bookable.length ? <form className="inline-form" onSubmit={(event) => save(event, createBooking)}>
              <label>Клиент<select name="client" required><option value="">Выберите клиента</option>{state.clients.map((client) => <option key={client.id} value={client.id}>{client.name}</option>)}</select></label>
              <label>Занятие<select name="slot" required value={bookingSlot?.id ?? ""} onChange={(event) => setBookingSlotId(event.target.value)}><option value="">Выберите занятие</option>{bookable.map((slot) => <option key={slot.id} value={slot.id}>{serviceName(slot.service)} · {formatDate(slot.date, "ru")} · {slot.time} · {slot.specialist}</option>)}</select></label>
              {bookingSlot?.kind === "pair" && <label key={bookingSlot.id}>Имя гостя или комментарий<input name="guestNote" maxLength={250} /></label>}
              <button className="button">Создать запись</button>
            </form> : <div className="card mb-4">
              <p className="mb-3">Нет активных занятий со свободными местами. Добавьте занятие, чтобы создать запись.</p>
              <button className="button" onClick={() => {
                setEditing(undefined); setFormVersion((version) => version + 1); setNotice(""); setSection("Расписание");
              }}>Перейти к созданию занятия</button>
            </div>}
            <div className="inline-form">
              <label>Участники занятия<select value={participantsSlot} onChange={(event) => setParticipantsSlot(event.target.value)}>
                <option value="">Все занятия</option>
                {state.slots.map((slot) => <option key={slot.id} value={slot.id}>{serviceName(slot.service)} · {formatDate(slot.date, "ru")} · {slot.time} · {slot.specialist}</option>)}
              </select></label>
              <button className="button" disabled={refreshing} onClick={() => void refresh()}>
                {refreshing ? "Обновляем…" : "Обновить записи"}
              </button>
            </div>
            <Table headers={["Клиент", "Услуга", "Дата и время", "Статус", "Действия"]}>
              {visibleBookings.map((booking) => {
                const slot = state.slots.find((item) => item.id === booking.slot);
                const duration = slot?.duration ?? state.services.find((item) => item.id === slot?.service)?.duration;
                const cutoff = slot && freeCancellationUntil(slot, slot.freeCancellationHours ?? state.freeCancellationHours);
                const manual = slot && slotBookingPolicy(slot) === "manual";
                const actions = {
                  approve: { label: "Подтвердить", notice: "Заявка подтверждена." },
                  attend: { label: slot?.kind === "pair" ? "Отметить посещение владельца" : "Отметить посещение", notice: "Посещение отмечено." },
                  "no-show": { label: "Отметить неявку", notice: "Неявка отмечена." },
                  reject: { label: "Отклонить", notice: "Заявка отклонена." },
                  cancel: { label: "Отменить запись", notice: "Запись отменена." },
                };
                const allowedActions = booking.status === "pending" ? ["approve", "reject"] as const
                  : booking.status === "confirmed" ? ["attend", "no-show", "cancel"] as const : [];
                const started = slot && classHasStarted(slot);
                const ended = slot && classHasEnded(slot, duration);
                return <tr key={booking.id}>
                  <td>{state.clients.find((client) => client.id === booking.client)?.name}{booking.guestNote && <p>{booking.guestNote}</p>}</td>
                  <td>{slot && serviceName(slot.service)}</td><td>{slot && `${formatDate(slot.date, "ru")} · ${slot.time}`}</td>
                  <td>{bookingStatuses[bookingDisplayStatus(booking, slot?.cancelled)]}
                    {booking.membershipId && <p>{bookingMembershipText(booking, state.memberships, "ru")}</p>}
                    {slot?.cancelled && (booking.status === "attended" || booking.status === "no_show") && <p>Занятие отменено</p>}
                    {booking.refundedAt ? <p>Занятие возвращено{booking.refundSource === "admin" && booking.refundReason && ` · ${booking.refundReason}`}</p>
                      : booking.membershipCharged && <p>Списано одно занятие</p>}
                    {booking.pairChargePending && <p>Резерв ждёт решения о списании</p>}
                    {booking.pairSettlement === "waive" && <p>Резерв освобождён без списания</p>}
                    {booking.pairSettledAt && <p>Решение от {formatDate(studioDateTime(booking.pairSettledAt).date, "ru")}</p>}
                  </td>
                  <td>{slot && !slot.cancelled && allowedActions.length > 0 && <div className="flex flex-wrap gap-2">
                    {allowedActions.filter((action) =>
                      (action !== "approve" || !ended) && (action !== "attend" || started) && (action !== "no-show" || ended)
                    ).map((action) => action === "approve" && manual ? <form key={action} className="inline-form !mb-0"
                      onSubmit={(event) => save(event, async (data) => {
                        const membershipId = String(data.get("membership") ?? "");
                        if (await persist({ type: "booking-status", id: booking.id, action, membershipId: membershipId === "single" ? undefined : membershipId })) setNotice(actions[action].notice);
                      })}>
                        <label>Условия записи<select name="membership" defaultValue="" required>
                          <option value="" disabled>Выберите способ подтверждения</option>
                          <option value="single">Разовое посещение</option>
                          {matchingMemberships(state, booking.client, slot).filter((item) => item.remaining > item.reserved)
                            .map((item) => <option key={item.id} value={item.id}>{item.name} · доступно {item.remaining - item.reserved}{item.expiresOn && ` · до ${formatDate(item.expiresOn, "ru")}`}</option>)}
                        </select></label>
                        <button className="button">{actions[action].label}</button>
                      </form> : <button className="button" key={action} onClick={async () => {
                      if (action === "cancel" && booking.membershipId && cutoff !== undefined && Date.now() > cutoff &&
                          !window.confirm(slot.kind === "pair" ? "При поздней отмене резерв сохранится до решения о списании. Отменить запись?"
                            : "При поздней отмене будет списано одно занятие. Отменить запись?")) return;
                      setNotice("");
                      if (await persist({ type: "booking-status", id: booking.id, action })) setNotice(actions[action].notice);
                    }}>{actions[action].label}</button>)}
                  </div>}
                  {booking.pairChargePending && <div className="mt-2 flex flex-wrap gap-2">
                    {!slot?.cancelled && <button className="button" type="button" onClick={async () => {
                      if (window.confirm("Списать одно парное занятие?") &&
                          await persist({ type: "pair-settlement", id: booking.id, decision: "charge" })) setNotice("Одно парное занятие списано.");
                    }}>Списать занятие</button>}
                    <button className="button" type="button" onClick={async () => {
                      if (await persist({ type: "pair-settlement", id: booking.id, decision: "waive" })) setNotice("Резерв освобождён без списания.");
                    }}>Освободить без списания</button>
                  </div>}
                  {booking.membershipCharged && !booking.refundedAt && <form className="inline-form mt-2" onSubmit={(event) => save(event, async (data) => {
                    if (await persist({ type: "booking-refund", id: booking.id, reason: String(data.get("reason")) })) {
                      setNotice("Занятие возвращено на абонемент.");
                    }
                  })}>
                    <label>Причина возврата<input name="reason" required /></label>
                    <button className="button">Вернуть занятие</button>
                  </form>}</td>
                </tr>;
              })}
            </Table>
            {visibleBookings.length === 0 && <p className="mt-4">Записей пока нет.</p>}
          </>
        )}
        {section === "Тарифы" && <MembershipPlans setNotice={setNotice} />}
        {section === "Абонементы" && (
          <>
          <form className="inline-form" onSubmit={(event) => save(event, async (data, form) => {
            const client = String(data.get("client"));
            const period = membershipPeriod(data);
            const name = String(data.get("name") ?? "").trim();
            if (!issuePlan && !name) { setNotice("Укажите название абонемента."); return; }
            const saved = issuePlan
              ? await persist({ type: "issue-membership-from-plan", client, planId: issuePlan.id, direction: period.direction })
              : await persist({ type: "new-membership", name, client, total: Number(data.get("total")), ...period });
            if (saved) {
              form.reset();
              setIssuePlanId("");
              setNotice("Абонемент добавлен.");
            }
          })}>
            <label>Клиент<select name="client" required><option value="">Выберите клиента</option>{state.clients.map((client) => <option key={client.id} value={client.id}>{client.name}</option>)}</select></label>
            <label>Тариф<select value={issuePlan?.id ?? ""} onChange={(event) => setIssuePlanId(event.target.value)}>
              <option value="">Без тарифа (вручную)</option>
              {issuePlans.map((item) => <option key={item.id} value={item.id}>{item.name} · {formatPrice(item.price_rsd, "ru")}</option>)}
            </select></label>
            {issuePlan ? <p>{issuePlan.total_sessions} занятий · срок тарифа {issuePlan.validity_days} дн.</p> : <>
              <label>Название<input required name="name" /></label>
              <label>Количество занятий<input required name="total" type="number" min="1" /></label>
            </>}
            <MembershipPeriodFields automatic={Boolean(issuePlan)} />
            <button className="button">Добавить абонемент</button>
          </form>
          <Table headers={["Клиент", "Абонемент", "Остаток", "Период и остаток"]}>
            {state.memberships.map((item) => <tr key={item.id}><td>{state.clients.find((client) => client.id === item.client)?.name}</td><td>{item.name}
              {item.planTerms && <p>{formatPrice(item.planTerms.price_rsd, "ru")} · {item.planTerms.validity_days} дн.</p>}
            </td><td>
              <strong>{item.remaining} / {item.total}</strong><p>В резерве: {item.reserved}</p><p>Доступно: {item.remaining - item.reserved}</p>
            </td><td>
              <form className="inline-form !mb-0" key={JSON.stringify([item.remaining, item.direction, item.startsOn, item.expiresOn])} onSubmit={(event) => save(event, async (data) => {
                if (await persist({ type: "membership", id: item.id, remaining: Number(data.get("remaining")), ...membershipPeriod(data) })) setNotice("Абонемент обновлён.");
              })}>
                <MembershipPeriodFields membership={item} />
                <label>Остаток<input aria-label={`Остаток занятий: ${item.name}`} name="remaining" type="number" required min={item.reserved} max={item.total} defaultValue={item.remaining} /></label>
                <button className="button">Сохранить</button>
              </form>
              {Boolean(item.planTerms?.freeze_days || item.freezes?.length) && <details className="mt-3">
                <summary>Заморозка · осталось {(item.planTerms?.freeze_days ?? 0) - (item.freezeDaysUsed ?? 0)} дн.</summary>
                {item.startsOn && item.startsOn <= state.today && item.expiresOn && item.expiresOn >= state.today &&
                  (item.planTerms?.freeze_days ?? 0) > (item.freezeDaysUsed ?? 0) &&
                  <form className="inline-form !mb-0" onSubmit={(event) => save(event, async (data, form) => {
                    if (await persist({ type: "freeze-membership", id: item.id,
                      startsOn: String(data.get("freezeStart")), endsOn: String(data.get("freezeEnd")) })) {
                      form.reset();
                      setNotice("Заморозка оформлена. Срок абонемента продлён.");
                    }
                  })}>
                    <label>Начало заморозки<input name="freezeStart" type="date" min={state.today} max={item.expiresOn} required /></label>
                    <label>Последний день заморозки<input name="freezeEnd" type="date" min={state.today} required /></label>
                    <button className="button">Оформить заморозку</button>
                  </form>}
                {item.freezes?.length > 0 && <ul className="space-y-2">
                  {item.freezes.map((freeze) => <li key={freeze.id}>
                    <p>{formatDate(freeze.starts_on, "ru")} — {formatDate(freeze.ends_on, "ru")}
                      {freeze.resumed_on && ` · завершена досрочно ${formatDate(freeze.resumed_on, "ru")}`}</p>
                    {!freeze.resumed_on && freeze.ends_on >= state.today && <button className="button" type="button" onClick={async () => {
                      setNotice("");
                      if (await persist({ type: "end-membership-freeze", id: item.id, freezeId: freeze.id })) {
                        setNotice("Заморозка завершена. Неиспользованные дни возвращены в лимит.");
                      }
                    }}>Завершить с сегодняшнего дня</button>}
                  </li>)}
                </ul>}
              </details>}
            </td></tr>)}
          </Table>
          </>
        )}
        </fieldset>
        <p className="notice" role="status">{notice}</p>
      </main>
    </div>
  );
}
