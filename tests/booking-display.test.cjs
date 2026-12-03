const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { test } = require("node:test");
const React = require("react");
const { renderToStaticMarkup } = require("react-dom/server");
const ts = require("typescript");

function loadSource(path, imports = {}) {
  const source = readFileSync(resolve(__dirname, "..", path), "utf8");
  const { outputText } = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX },
  });
  const result = {};
  new Function("require", "exports", outputText)((name) => imports[name] ?? require(name), result);
  return result;
}

const domain = loadSource("lib/demo.ts");
const model = loadSource("lib/supabase/model.ts", { "@/lib/demo": domain });

test("the Telegram route uses normal login before it renders the existing studio", async () => {
  let session = {};
  const Login = () => null;
  const Studio = () => null;
  const Provider = () => null;
  const page = loadSource("app/telegram/page.tsx", {
    "@/components/login": { Login },
    "@/components/studio": { Studio },
    "@/components/studio-data": { StudioDataProvider: Provider },
    "@/lib/supabase/server": { studioSession: async () => session },
  }).default;
  const props = { searchParams: Promise.resolve({ tab: "schedule" }) };
  const guest = await page(props);
  assert.equal(guest.type, Login);
  assert.equal(guest.props.admin, false);
  assert.equal(guest.props.telegramTab, "schedule");
  session = { userId: "client" };
  const signedIn = await page(props);
  assert.equal(signedIn.type, Provider);
  assert.equal(signedIn.props.children.type, Studio);
  assert.equal(signedIn.props.children.props.initialTab, "schedule");
  const unknownTab = await page({ searchParams: Promise.resolve({ tab: "https://other.example/" }) });
  assert.equal(unknownTab.props.children.props.initialTab, "catalog");
});

test("Telegram sign-in returns only to a supported local section after Supabase accepts it", async () => {
  let error = { code: "invalid_credentials" };
  const { login } = loadSource("app/auth-actions.ts", {
    "next/navigation": { redirect: (url) => { throw new Error(url); } },
    "@/lib/supabase/server": { serverClient: async () => ({ auth: { signInWithPassword: async () => ({ error }) } }) },
  });
  const form = new FormData();
  for (const [key, value] of Object.entries({ email: "test@example.com", password: "example", destination: "telegram", tab: "account" })) {
    form.set(key, value);
  }
  assert.equal(await login("", form), "Неверный email или пароль.");
  error = null;
  await assert.rejects(login("", form), { message: "/telegram?tab=account" });
  form.set("tab", "//other.example");
  await assert.rejects(login("", form), { message: "/telegram" });
});

test("booking labels use the linked pass and distinguish identical unactivated passes", () => {
  const first = { id: "first-12345678", client: "client", name: "Group 6", autoActivation: true, startsOn: null, expiresOn: null };
  const second = { ...first, id: "second-87654321" };
  const booking = { client: "client", membershipId: second.id };
  assert.equal(model.bookingMembershipText(booking, [first, second], "en"),
    "Membership: Group 6 · awaiting activation · #87654321");
  const activated = { ...second, startsOn: "2099-12-01", expiresOn: "2099-12-30" };
  assert.equal(model.bookingMembershipText(booking, [first, activated], "en"),
    `Membership: Group 6 · from ${domain.formatDate(activated.startsOn, "en")} through ${domain.formatDate(activated.expiresOn, "en")}`);
  assert.equal(model.bookingMembershipText(booking, [{ ...second, client: "other" }], "en"), "Membership: details unavailable");
  assert.equal(model.bookingMembershipText({ ...booking, membershipId: null }, [first, second], "en"), null);
});

test("the CRM calendar uses Monday through Sunday across month and DST boundaries", () => {
  const { scheduleCalendarRange } = loadSource("lib/supabase/schedule-time.ts");
  assert.deepEqual(scheduleCalendarRange("2030-03-31", "week"), { first: "2030-03-25", last: "2030-03-31" });
  assert.deepEqual(scheduleCalendarRange("2026-12-01", "week"), { first: "2026-11-30", last: "2026-12-06" });
  assert.deepEqual(scheduleCalendarRange("2030-10-27", "day"), { first: "2030-10-27", last: "2030-10-27" });
});

test("the schedule offers the correct repeat action after either cancellation", () => {
  const slot = {
    id: "slot", service: "service", date: "2099-12-03", time: "09:30",
    specialist: "Anna", kind: "group", capacity: 1, occupiedSeats: 0, startsAt: "2099-12-03T08:30:00Z",
  };
  const state = {
    today: "2099-11-29", freeCancellationHours: 12, services: [{ id: "service", direction: "pilates", name: { ru: "Пилатес" } }],
    slots: [slot], clients: [{ id: "client", name: "Клиент" }], memberships: [], membershipPlans: [], bookings: [],
  };
  let tab = "schedule";
  let command;
  const { Studio } = loadSource("components/studio.tsx", {
    react: { ...React, useState: (initial) => [initial === "catalog" ? tab : initial, () => {}] },
    "@/lib/demo": domain,
    "@/lib/supabase/model": model,
    "@/app/auth-actions": { logout() {} },
    "./studio-data": {
      useVisibleStudioRefresh() {},
      useStudioData: () => ({
        state, clientId: "client", busy: false, refreshing: false, refresh() {},
        async save(value) { command = value; return true; },
      }),
    },
    "./schedule-filters": { ScheduleFilters: () => null, useScheduleFilters: (slots) => ({ visible: slots }) },
    "./telegram-link": { TelegramLink: () => null },
  });
  const render = () => renderToStaticMarkup(React.createElement(Studio));

  function findButton(node, label) {
    if (Array.isArray(node)) return node.map((item) => findButton(item, label)).find(Boolean);
    if (!React.isValidElement(node)) return undefined;
    if (node.type === "button" && node.props.children === label) return node;
    return findButton(node.props.children, label);
  }

  const pass = { id: "pass", client: "client", name: "Абонемент", direction: "pilates", startsOn: "2099-12-01", expiresOn: "2099-12-31", total: 2, remaining: 1, reserved: 0 };
  assert(findButton(Studio(), "Отправить заявку"));
  state.memberships = [pass];
  assert(findButton(Studio(), "Записаться"));
  state.memberships = [{ ...pass, planTerms: { service_ids: ["other-service"] } }];
  assert(findButton(Studio(), "Отправить заявку"));
  state.memberships = [{ ...pass, planTerms: { service_ids: [slot.service] } }];
  assert(findButton(Studio(), "Записаться"));
  for (const [status, label] of [
    ["pending", "Ожидает подтверждения"], ["confirmed", "Вы записаны"], ["attended", "Посещение отмечено"],
  ]) {
    state.bookings = [{ id: "active", client: "client", slot: slot.id, status, cancellationSource: null }];
    assert(findButton(Studio(), label).props.disabled);
  }
  for (const source of ["client", "admin"]) {
    state.bookings = [{ id: "old", client: "client", slot: slot.id, status: "cancelled", cancellationSource: source }];
    state.memberships = [];
    assert(findButton(Studio(), "Подать заявку повторно"));
    state.memberships = [pass];
    const button = findButton(Studio(), "Записаться повторно");
    assert(button && !button.props.disabled);
    button.props.onClick();
    assert.deepEqual(command, { type: "booking", slot: slot.id });
  }

  slot.occupiedSeats = 1;
  assert(findButton(Studio(), "Мест нет").props.disabled);
  slot.occupiedSeats = 0;
  slot.startsAt = "2000-01-01T00:00:00Z";
  assert(findButton(Studio(), "Занятие уже началось").props.disabled);
  slot.cancelled = true;
  assert(!findButton(Studio(), "Записаться повторно"));
  tab = "account";
  assert(render().includes("Осталось занятий: 1 / 2 · В резерве: 0 · Доступно для записи: 1"));

  const { Admin } = loadSource("components/admin.tsx", {
    react: { ...React, useState: (initial) => [initial === "Обзор" ? "Абонементы" : initial, () => {}] },
    "@/lib/demo": domain,
    "@/lib/supabase/model": model,
    "@/app/auth-actions": { logout() {} },
    "@/lib/supabase/schedule-time": loadSource("lib/supabase/schedule-time.ts"),
    "./studio-data": {
      useVisibleStudioRefresh() {},
      useStudioData: () => ({ state, busy: false, refreshing: false, refresh() {}, async save() { return true; } }),
    },
    "./schedule-filters": { ScheduleFilters: () => null, useScheduleFilters: (slots) => ({ visible: slots }) },
    "./employees": { Employees: () => null, directions: { pilates: "Пилатес", beauty: "Косметология" } },
    "./membership-plans": { MembershipPlans: () => null },
    "./client-invitation": { ClientInvitation: () => null },
    "./schedule-templates": { ScheduleTemplates: () => null },
    "@/app/schedule-actions": { saveClassEdit() {} },
  });
  const crm = renderToStaticMarkup(React.createElement(Admin));
  assert(crm.includes("В резерве: 0") && crm.includes("Доступно: 1"));

  state.memberships = [{ ...pass, autoActivation: true, startsOn: null, expiresOn: null }];
  assert.equal(model.bookingMode(state, "client", slot), "book");
  assert(render().includes("Ожидает активации · можно записываться"));
  assert(renderToStaticMarkup(React.createElement(Admin)).includes("Ожидает активации при первом посещении"));

  const freeze = { id: "freeze", starts_on: slot.date, ends_on: slot.date, resumed_on: null };
  state.memberships = [{ ...pass, freezeDaysUsed: 1, freezes: [freeze] }];
  assert.equal(model.membershipStatus(state.memberships[0], slot.date), "frozen");
  assert.equal(model.bookingMode(state, "client", slot), "request");
  assert(renderToStaticMarkup(React.createElement(Admin)).includes("Заморозка · осталось"));
  freeze.resumed_on = slot.date;
  assert.equal(model.bookingMode(state, "client", slot), "book");

  tab = "schedule";
  Object.assign(slot, { kind: "pair", capacity: 2, cancelled: false, startsAt: "2099-12-03T08:30:00Z", bookingPolicy: "manual" });
  state.bookings = [];
  assert(render().includes("Парное"));
  assert(findButton(Studio(), "Отправить заявку"));
  assert(render().includes("Тренировка для пары свободна"));
  slot.occupiedSeats = 1;
  assert(render().includes("Парная тренировка занята"));
  assert(!findButton(Studio(), "Отправить заявку"));
  slot.occupiedSeats = 0;
  state.services[0].adminOnly = true;
  assert(findButton(Studio(), "Запись через администратора").props.disabled);
  state.services[0].adminOnly = false;
  state.services[0].active = false;
  assert(!findButton(Studio(), "Отправить заявку"));
  state.services[0].active = true;

  tab = "bookings";
  state.bookings = [{
    id: "late", client: "client", slot: slot.id, status: "cancelled", cancellationSource: "client",
    lateCancellation: true, membershipCharged: true, refundedAt: null,
  }];
  assert(render().includes("Поздняя отмена") && render().includes("Списано одно занятие"));
  state.bookings[0].refundedAt = "2099-12-03T08:33:00Z";
  assert(render().includes("Одно занятие возвращено на абонемент"));
});
