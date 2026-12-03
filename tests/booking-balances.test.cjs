const assert = require("node:assert/strict");
const { readdirSync, readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { test } = require("node:test");
const { PGlite } = require("@electric-sql/pglite");
const { btree_gist } = require("@electric-sql/pglite/contrib/btree_gist");
const { pgcrypto } = require("@electric-sql/pglite/contrib/pgcrypto");
const { createHmac } = require("node:crypto");

const sqlRoot = resolve(__dirname, "../supabase");
const migrations = readdirSync(resolve(sqlRoot, "migrations")).sort();
const latest = "20261125000700_harmony_attendance_balance.sql";
const cancellationRules = "20261125000900_harmony_cancellation_and_refunds.sql";
const serviceConfiguration = "20261130001300_harmony_service_configuration.sql";
const exclusivePairs = "20261130001400_harmony_exclusive_pair_bookings.sql";
const recurringSchedule = "20261201001700_harmony_recurring_schedule.sql";
const telegramLink = "20261203001800_harmony_telegram_link.sql";
const uuid = (prefix, suffix) => `${prefix}0000000-0000-4000-8000-${String(suffix).padStart(12, "0")}`;
const admin = uuid(7, 1);
const client = uuid(7, 2);
const otherClient = uuid(7, 3);
const profile = uuid(1, 1);
const legacyMembership = uuid(6, 1);

async function fixture(t, { legacy = false, beforeServiceConfiguration = false, beforeExclusivePairs = false, recurring = false, beforeRecurring = false, telegram = false } = {}) {
  const db = new PGlite({ extensions: { ...(recurring || beforeRecurring ? { btree_gist } : {}), ...(telegram ? { pgcrypto } : {}) } });
  t.after(() => db.close());
  const query = (statement, values) => db.query(statement, values);
  const row = async (statement, values) => (await query(statement, values)).rows[0];
  const migrate = (file) => db.exec(readFileSync(resolve(sqlRoot, "migrations", file), "utf8"));
  await db.exec(`
    create role anon;
    create role authenticated;
    create schema auth;
    create table auth.users (id uuid primary key, email text, email_confirmed_at timestamptz, phone text);
    grant usage on schema auth to authenticated;
    create function auth.uid() returns uuid language sql as
      $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
    create function auth.jwt() returns jsonb language sql as
      $$ select nullif(current_setting('request.jwt.claims', true), '')::jsonb $$;
  `);
  for (const file of migrations.filter((file) => (!legacy || file < latest) &&
    (!beforeServiceConfiguration || file < serviceConfiguration) &&
    (!beforeExclusivePairs || file < exclusivePairs) && file !== recurringSchedule && file !== telegramLink)) await migrate(file);
  await db.exec(readFileSync(resolve(sqlRoot, "seed.sql"), "utf8"));
  if (recurring) await migrate(recurringSchedule);
  if (telegram) await migrate(telegramLink);
  await query("insert into auth.users(id) values ($1), ($2), ($3)", [admin, client, otherClient]);
  await query("insert into harmony_private.admin_users values ($1)", [admin]);
  await query("update public.clients set auth_user_id = $1 where id = $2", [client, profile]);
  await query("update public.clients set auth_user_id = $1 where id = $2", [otherClient, uuid(1, 3)]);
  await query(
    "update public.memberships set starts_on = current_date - 30, expires_on = current_date - 1 where id = $1",
    [legacyMembership],
  );

  async function as(user, task, claims = {}) {
    await db.exec("begin; set local role authenticated;");
    try {
      await query("select set_config('request.jwt.claim.sub', $1, true)", [user]);
      await query("select set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
      const result = await task();
      await db.exec("commit;");
      return result;
    } catch (error) {
      await db.exec("rollback;");
      throw error;
    }
  }

  return {
    query, row, as, migrate,
    exec: (statement) => db.exec(statement),
    async addClass(number, { service = uuid(3, 1), kind = "group", day = number, capacity = kind === "individual" ? 1 : 2 } = {}) {
      const id = uuid(8, number);
      await query(
        `insert into public.classes(id, trainer_id, service_id, starts_at, kind, capacity)
         values ($1, $2, $3, (date_trunc('day', now() at time zone 'Europe/Belgrade')
           + $4::int * interval '1 day' + interval '12 hours') at time zone 'Europe/Belgrade', $5, $6)`,
        [id, uuid(2, 1), service, day, kind, capacity],
      );
      return id;
    },
    issue: (count, { direction = "pilates", starts = -2, expires = 30 } = {}) => as(admin, () => row(`
      select * from public.save_studio_membership(
        $3, (now() at time zone 'Europe/Belgrade')::date + $4::int,
        (now() at time zone 'Europe/Belgrade')::date + $5::int, $1,
        p_client_id => $2, p_name => 'Test pass', p_total => $1
      )
    `, [count, profile, direction, starts, expires])),
    book: (classId, user = client) => as(user, () => row("select * from public.create_booking($1)", [classId])),
    change: (bookingId, action, user = admin) => as(user, () => row("select * from public.change_booking($1, $2)", [bookingId, action])),
    refund: (bookingId, reason, user = admin) => as(user, () => row("select * from public.refund_studio_booking($1, $2)", [bookingId, reason])),
    move: (classId, minutes) => query("update public.classes set starts_at = clock_timestamp() + $2::int * interval '1 minute' where id = $1", [classId, minutes]),
    balance: (id) => row(`
      select remaining_sessions as remaining, reserved_sessions as reserved,
             remaining_sessions - reserved_sessions as available
      from public.memberships where id = $1
    `, [id]),
    async seats(id) {
      return (await row("select occupied_seats from public.classes where id = $1", [id])).occupied_seats;
    },
  };
}

test("a cancelled booking can be submitted again only while a seat and future class are available", async (t) => {
  const db = await fixture(t);
  const classId = await db.addClass(1, { capacity: 1 });
  const request = await db.book(classId);
  assert.equal(request.status, "pending");
  await db.change(request.id, "reject");
  await assert.rejects(db.change(request.id, "approve"), { code: "42501" });
  assert.equal(await db.seats(classId), 0);
  const firstRetry = await db.book(classId);
  assert.equal(firstRetry.status, "pending");
  await db.change(firstRetry.id, "approve");
  assert.equal((await db.change(firstRetry.id, "cancel")).cancellation_source, "admin");
  await assert.rejects(db.change(firstRetry.id, "attend"), { code: "42501" });
  const secondRetry = await db.book(classId);
  assert.notEqual(secondRetry.id, firstRetry.id);
  assert.equal(secondRetry.status, "pending");
  assert.equal((await db.change(secondRetry.id, "cancel", client)).cancellation_source, "client");

  const membership = await db.issue(1);
  const direct = await db.book(classId);
  assert.equal(direct.status, "confirmed");
  assert.equal(direct.membership_id, membership.id);
  await assert.rejects(db.book(classId), { code: "23505" });
  await db.change(direct.id, "cancel");
  const occupied = await db.book(classId, otherClient);
  await assert.rejects(db.book(classId), { code: "23514" });
  await db.change(occupied.id, "cancel", otherClient);

  const beforeClassCancellation = await db.book(classId);
  assert.equal(beforeClassCancellation.status, "confirmed");
  assert.notEqual(beforeClassCancellation.id, direct.id);
  await db.as(admin, () => db.query("update public.classes set status = 'cancelled' where id = $1", [classId]));
  await assert.rejects(db.book(classId), { code: "23514" });
  assert.equal((await db.row("select cancellation_source from public.bookings where id = $1", [beforeClassCancellation.id])).cancellation_source, "class");
  assert.equal(await db.seats(classId), 0);
  assert.deepEqual(await db.balance(membership.id), { remaining: 1, reserved: 0, available: 1 });
  await db.as(admin, () => db.query("update public.classes set status = 'scheduled', starts_at = now() - interval '1 minute' where id = $1", [classId]));
  await assert.rejects(db.book(classId), { code: "HF003" });
});

test("plans preserve issued terms, limit eligible services, and protect catalog writes", async (t) => {
  const db = await fixture(t);
  const serviceA = uuid(3, 1), serviceB = uuid(3, 2), serviceC = uuid(3, 9);
  await db.query(`insert into public.services(id,direction,name,duration_minutes,price_amount)
    values($1,'pilates','{"ru":"Test","en":"Test","sr":"Test"}',50,1000)`, [serviceC]);
  await db.query(`insert into public.trainer_services(trainer_id,service_id,direction)
    values($1,$2,'pilates'),($1,$3,'pilates') on conflict do nothing`, [uuid(2, 1), serviceB, serviceC]);
  const savePlan = ({ id = null, name = "Test plan", price = 8000, total = 4, validity = 30, freeze = 10, active = true, services = [serviceA, serviceB], user = admin } = {}) =>
    db.as(user, () => db.row("select public.save_membership_plan($1,$2,$3,$4,$5,$6,$7,$8) as id",
      [name, price, total, validity, freeze, active, services, id])).then((result) => result.id);
  const issueFromPlan = (id, user = admin) => db.as(user, () => db.row(`select * from public.issue_studio_membership_from_plan(
    $1,$2,'pilates'
  )`, [id, profile]));

  const slotA = await db.addClass(1);
  const slotB = await db.addClass(2, { service: serviceB });
  const slotC = await db.addClass(3, { service: serviceC });
  const slotA2 = await db.addClass(4);
  const pendingA = await db.book(slotA);
  const pendingC = await db.book(slotC);
  const plan = await savePlan();
  assert.notEqual(await savePlan(), plan, "same display terms can belong to distinct plans");
  assert.equal((await db.as(client, () => db.query("select id from public.membership_plans"))).rowCount, 0);
  assert.equal((await db.as(client, () => db.query("select service_id from public.membership_plan_services"))).rowCount, 0);
  await assert.rejects(savePlan({ user: client }), { code: "42501" });
  await assert.rejects(issueFromPlan(plan, client), { code: "42501" });
  await assert.rejects(savePlan({ id: plan, services: [uuid(3, 999)] }), { code: "23514" });
  assert.equal((await db.query("select service_id from public.membership_plan_services where plan_id = $1", [plan])).rowCount, 2);

  const issued = await issueFromPlan(plan);
  const original = {
    name: "Test plan", price_rsd: 8000, total_sessions: 4, validity_days: 30, freeze_days: 10, service_ids: [serviceA, serviceB],
  };
  assert.deepEqual(issued.plan_terms, original);
  assert.equal(issued.auto_activation, true);
  assert.equal(issued.starts_on, null);
  assert.equal(issued.expires_on, null);
  assert.equal(issued.reserved_sessions, 1);
  assert.equal(await db.seats(slotA), 1);
  assert.equal((await db.row("select status from public.bookings where id = $1", [pendingA.id])).status, "confirmed");
  assert.equal((await db.row("select status from public.bookings where id = $1", [pendingC.id])).status, "pending");
  assert.equal((await db.book(slotB)).membership_id, issued.id);
  await assert.rejects(db.query("update public.classes set service_id = $1 where id = $2", [serviceC, slotB]), { code: "HF020" });
  await assert.rejects(db.query("update public.memberships set plan_terms = '{}'::jsonb where id = $1", [issued.id]), { code: "23514" });

  await savePlan({ id: plan, name: "Changed", price: 9000, total: 5, validity: 31, freeze: 0, services: [serviceC] });
  assert.equal((await db.book(slotA2)).membership_id, issued.id);
  assert.deepEqual((await db.row("select plan_terms from public.memberships where id = $1", [issued.id])).plan_terms, original);
  const fresh = await issueFromPlan(plan);
  assert.deepEqual(fresh.plan_terms, { name: "Changed", price_rsd: 9000, total_sessions: 5, validity_days: 31, freeze_days: 0, service_ids: [serviceC] });
  assert.equal((await db.row("select membership_id from public.bookings where id = $1", [pendingC.id])).membership_id, fresh.id);
  await savePlan({ id: plan, active: false, services: [serviceC] });
  await assert.rejects(issueFromPlan(plan), { code: "HF010" });
  await assert.rejects(issueFromPlan(await savePlan({ services: [] })), { code: "HF011" });
  const legacy = await db.row("select plan_id, plan_terms from public.memberships where id = $1", [legacyMembership]);
  assert.deepEqual(legacy, { plan_id: null, plan_terms: null });
  const asClient = await db.as(client, () => db.row("select public.load_studio_snapshot(false) as data"));
  assert.deepEqual(asClient.data.membership_plans, []);
  assert.deepEqual(asClient.data.memberships.find((membership) => membership.id === issued.id).plan_terms, original);
});

test("automatic activation settles the first charged visit using the saved inclusive period", async (t) => {
  const db = await fixture(t);
  const savePlan = (days, id = null) => db.as(admin, () => db.row(
    "select public.save_membership_plan('Activation test',8000,4,$1,0,true,array[$2::uuid],$3) as id",
    [days, uuid(3, 1), id],
  ));
  const { id: planId } = await savePlan(30);
  const issue = () => db.as(admin, () => db.row(
    "select * from public.issue_studio_membership_from_plan($1,$2,'pilates')", [planId, profile],
  ));
  const pass = await issue();
  await savePlan(31, planId);
  const period = (id = pass.id) => db.row(
    "select starts_on::text, expires_on::text from public.memberships where id = $1", [id],
  );
  const waiting = { starts_on: null, expires_on: null };
  const visitClass = await db.addClass(1);
  const freeClass = await db.addClass(2);
  const heldClass = await db.addClass(3, { day: 45 });
  const visit = await db.book(visitClass);
  const free = await db.book(freeClass);
  const held = await db.book(heldClass);
  assert.equal(visit.membership_id, pass.id);
  assert.deepEqual(await period(), waiting);
  assert.deepEqual(await db.balance(pass.id), { remaining: 4, reserved: 3, available: 1 });
  await db.change(free.id, "cancel", client);
  assert.deepEqual(await period(), waiting);
  assert.deepEqual(await db.balance(pass.id), { remaining: 4, reserved: 2, available: 2 });
  await assert.rejects(db.change(visit.id, "attend"));
  assert.deepEqual(await period(), waiting);

  const visitPeriod = await db.row(`
    update public.classes set starts_at =
      (((now() at time zone 'Europe/Belgrade')::date - 1) + time '00:05') at time zone 'Europe/Belgrade'
    where id = $1 returning (starts_at at time zone 'Europe/Belgrade')::date::text as starts_on,
      ((starts_at at time zone 'Europe/Belgrade')::date + 29)::text as expires_on
  `, [visitClass]);
  await db.change(visit.id, "attend");
  assert.deepEqual(await period(), visitPeriod);
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 1, available: 2 });
  await assert.rejects(db.change(visit.id, "attend"));
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 1, available: 2 });
  const afterExpiry = await db.book(await db.addClass(4, { day: 46 }));
  assert.equal(afterExpiry.status, "pending");
  const lastDayClass = await db.addClass(7, { day: 28 });
  const lastDay = await db.book(lastDayClass);
  assert.equal(lastDay.membership_id, pass.id);
  const dayAfterExpiry = await db.book(await db.addClass(8, { day: 29 }));
  assert.equal(dayAfterExpiry.status, "pending");
  await db.change(held.id, "cancel", client);
  await db.move(lastDayClass, -5);
  await db.change(lastDay.id, "attend");
  assert.deepEqual(await period(), visitPeriod);
  assert.deepEqual(await db.balance(pass.id), { remaining: 2, reserved: 0, available: 2 });
  await assert.rejects(db.query(
    "update public.memberships set starts_on = starts_on + 1, expires_on = expires_on + 1 where id = $1", [pass.id],
  ), { code: "23514" });
  await db.as(admin, () => db.row(
    "select * from public.save_studio_membership('pilates',null,null,2,p_membership_id => $1)", [pass.id],
  ));
  assert.deepEqual(await period(), visitPeriod);

  await db.change(afterExpiry.id, "reject");
  await db.change(dayAfterExpiry.id, "reject");
  const latePass = await issue();
  const lateClass = await db.addClass(5, { day: 40 });
  const late = await db.book(lateClass);
  // The class originally fell outside the first pass. Move it into the
  // cancellation window after the new pass has reserved it.
  const lateDate = await db.row(`
    update public.classes set starts_at = clock_timestamp() + interval '30 minutes'
    where id = $1 returning (starts_at at time zone 'Europe/Belgrade')::date::text as starts_on,
      ((starts_at at time zone 'Europe/Belgrade')::date + 30)::text as expires_on
  `, [lateClass]);
  assert.equal(late.membership_id, latePass.id);
  await db.change(late.id, "cancel", client);
  assert.deepEqual(await period(latePass.id), lateDate);
  assert.deepEqual(await db.balance(latePass.id), { remaining: 3, reserved: 0, available: 3 });
  await db.refund(late.id, "Activation test refund");
  assert.deepEqual(await period(latePass.id), lateDate);
  assert.deepEqual(await db.balance(latePass.id), { remaining: 4, reserved: 0, available: 4 });

  const laterPass = await issue();
  const missedClass = await db.addClass(9, { day: 60 });
  const missed = await db.book(missedClass);
  assert.equal(missed.membership_id, laterPass.id);
  await db.move(missedClass, -120);
  await db.change(missed.id, "no-show");
  assert.deepEqual(await period(laterPass.id), waiting);
  assert.deepEqual(await db.balance(laterPass.id), { remaining: 3, reserved: 0, available: 3 });
});

test("freeze history, overlap, limits, booking conflicts, and early resumption are enforced by RPCs", async (t) => {
  const db = await fixture(t);
  const { id: plan } = await db.as(admin, () => db.row(
    "select public.save_membership_plan('Freeze test',8000,8,30,10,true,array[$1::uuid]) as id", [uuid(3, 1)],
  ));
  const pass = await db.as(admin, () => db.row(
    "select * from public.issue_studio_membership_from_plan($1,$2,'pilates')", [plan, profile],
  ));
  const freeze = (from, until, user = admin) => db.as(user, () => db.row(`
    select public.manage_membership_freeze($1,
      (now() at time zone 'Europe/Belgrade')::date + $2::int,
      (now() at time zone 'Europe/Belgrade')::date + $3::int) as id
  `, [pass.id, from, until]));
  const end = (id) => db.as(admin, () => db.row(
    "select public.manage_membership_freeze($1,p_freeze_id=>$2)", [pass.id, id],
  ));
  const status = () => db.row(`
    select freeze_days_used as used, expires_on - starts_on + 1 as validity
    from public.memberships where id = $1
  `, [pass.id]);

  await assert.rejects(freeze(0, 1), { code: "HF013" });
  await assert.rejects(freeze(0, 1, client), { code: "42501" });
  const activationClass = await db.addClass(1);
  const visit = await db.book(activationClass);
  await db.query(`
    update public.classes set starts_at =
      (((now() at time zone 'Europe/Belgrade')::date - 1) + time '12:00') at time zone 'Europe/Belgrade'
    where id = $1
  `, [activationClass]);
  await db.change(visit.id, "attend");
  await assert.rejects(freeze(-1, 1), { code: "HF013" });
  const blockedClass = await db.addClass(2);
  const confirmed = await db.book(blockedClass);
  await assert.rejects(freeze(2, 4), (error) => {
    assert.equal(error.code, "HF012");
    assert.equal(JSON.parse(error.detail)[0].id, confirmed.id);
    return true;
  });
  assert.deepEqual(await status(), { used: 0, validity: 30 });
  await db.change(confirmed.id, "cancel", client);
  const before = await db.balance(pass.id);
  const first = await freeze(2, 4);
  assert.deepEqual(await status(), { used: 3, validity: 33 });
  assert.deepEqual(await db.balance(pass.id), before);
  await assert.rejects(freeze(4, 5), { code: "HF015" });
  await assert.rejects(freeze(6, 13), { code: "HF014" });
  assert.equal((await db.book(blockedClass)).status, "pending");
  await db.as(admin, () => db.row(
    "select * from public.save_studio_membership('pilates',null,null,7,p_membership_id => $1)", [pass.id],
  ));
  const pending = await db.row("select status from public.bookings where class_id = $1 and status = 'pending'", [blockedClass]);
  assert.equal(pending.status, "pending");
  const third = await db.addClass(3, { day: 10 });
  const normal = await db.book(third);
  assert.equal(normal.membership_id, pass.id);
  await assert.rejects(db.query(`
    update public.classes set starts_at = (select starts_at from public.classes where id = $2) where id = $1
  `, [third, blockedClass]), { code: "HF016" });

  const extendedClass = await db.addClass(4, { day: 31 });
  const extended = await db.book(extendedClass);
  assert.equal(extended.membership_id, pass.id);
  await assert.rejects(end(first.id), (error) => {
    assert.equal(error.code, "HF012");
    assert.equal(JSON.parse(error.detail)[0].id, extended.id);
    return true;
  });
  assert.deepEqual(await status(), { used: 3, validity: 33 });
  await db.change(extended.id, "cancel", client);
  const second = await freeze(6, 7);
  assert.deepEqual(await status(), { used: 5, validity: 35 });
  const beforeEnd = await db.balance(pass.id);
  await end(first.id);
  assert.deepEqual(await status(), { used: 2, validity: 32 });
  assert.deepEqual(await db.balance(pass.id), beforeEnd);
  await assert.rejects(end(first.id), { code: "HF013" });
  const customer = await db.as(client, () => db.row("select public.load_studio_snapshot(false) as data"));
  const history = customer.data.memberships.find((item) => item.id === pass.id).freezes;
  assert.deepEqual(history.map((item) => item.id), [first.id, second.id]);
  assert.ok(history[0].resumed_on);
  assert.equal(history[1].resumed_on, null);
  assert.equal((await db.as(otherClient, () => db.query(
    "select id from public.membership_freezes where membership_id = $1", [pass.id],
  ))).rowCount, 0);
  const current = await freeze(0, 1);
  // Simulate one elapsed calendar day while keeping the two-day freeze and
  // its extension the same. Today is the new start of usable time.
  await db.query("update public.membership_freezes set starts_on = starts_on - 1, ends_on = ends_on - 1 where id = $1", [current.id]);
  await end(current.id);
  assert.deepEqual(await status(), { used: 3, validity: 33 });
  await assert.rejects(db.as(admin, () => db.query(
    "update public.memberships set freeze_days_used = 0 where id = $1", [pass.id],
  )), { code: "42501" });
});

test("service configuration preserves historical terms and settles manual bookings independently", async (t) => {
  const db = await fixture(t, { beforeServiceConfiguration: true });
  const oldClass = await db.addClass(1);
  const oldPass = await db.issue(4);
  const oldBooking = await db.book(oldClass);
  const oldBalance = await db.balance(oldPass.id);
  await db.as(admin, () => db.query("update public.studio_settings set free_cancellation_hours = 9"));
  await db.migrate(serviceConfiguration);
  const terms = (id) => db.row(`select duration_minutes, free_cancellation_hours, kind, capacity,
    price_amount::text, schedule_color, booking_policy from public.classes where id = $1`, [id]);
  const oldTerms = await terms(oldClass);
  assert.equal(oldTerms.free_cancellation_hours, 9);
  assert.equal(oldTerms.booking_policy, "membership_auto");
  assert.equal((await db.row("select membership_id from public.bookings where id = $1", [oldBooking.id])).membership_id, oldPass.id);
  assert.deepEqual(await db.balance(oldPass.id), oldBalance);

  const pairService = uuid(3, 10), procedureService = uuid(3, 11);
  const addService = (id, kind, capacity, actor = admin) => db.as(actor, () => db.query(`
    insert into public.services(id,direction,name,duration_minutes,price_amount,kind,max_capacity,
      booking_policy,free_cancellation_hours,schedule_color)
    values($1,'pilates','{"ru":"Test","en":"Test","sr":"Test"}',50,2500,$2,$3,'manual',6,'#123456')
  `, [id, kind, capacity]));
  await assert.rejects(addService(pairService, "pair", 2, client), { code: "42501" });
  await assert.rejects(addService(pairService, "pair", 3), { code: "23514" });
  await addService(pairService, "pair", 2);
  await addService(procedureService, "procedure", 1);
  await db.query(`insert into public.trainer_services(trainer_id, service_id, direction)
    values ($1,$2,'pilates'),($1,$3,'pilates')`, [uuid(2, 1), pairService, procedureService]);

  const createPlan = (service) => db.as(admin, () => db.row(
    "select public.save_membership_plan('Manual pass',8000,4,30,10,true,array[$1::uuid]) as id", [service],
  ));
  const issue = (plan, recipient) => db.as(admin, () => db.row(
    "select * from public.issue_studio_membership_from_plan($1,$2,'pilates')", [plan, recipient],
  ));
  const { id: plan } = await createPlan(pairService);
  const first = await issue(plan, profile);
  const second = await issue(plan, uuid(1, 3));
  const pair = await db.addClass(2, { service: pairService, kind: "pair" });
  const procedure = await db.addClass(3, { service: procedureService, kind: "procedure", capacity: 1 });
  const firstRequest = await db.book(pair);
  const secondRequest = await db.as(admin, () => db.row(
    "select * from public.create_booking($1,$2)", [pair, uuid(1, 3)],
  ));
  assert.equal(firstRequest.status, "pending");
  assert.equal(secondRequest.status, "pending");
  assert.equal(await db.seats(pair), 2);
  await assert.rejects(db.as(admin, () => db.row("select * from public.create_booking($1,$2)", [pair, uuid(1, 2)])), { code: "23514" });
  await assert.rejects(db.book(pair), { code: "23505" });
  const approve = (request, membership, actor = admin) => db.as(actor, () => db.row(
    "select * from public.change_booking($1,'approve',$2)", [request.id, membership.id],
  ));
  await assert.rejects(approve(firstRequest, first, client), { code: "42501" });
  await assert.rejects(approve(firstRequest, second), { code: "HF001" });
  await assert.rejects(approve(firstRequest, oldPass), { code: "HF001" });
  await approve(firstRequest, first);
  await approve(secondRequest, second);
  assert.deepEqual(await db.balance(first.id), { remaining: 4, reserved: 1, available: 3 });
  assert.deepEqual(await db.balance(second.id), { remaining: 4, reserved: 1, available: 3 });
  assert.equal((await db.row("select starts_on from public.memberships where id = $1", [first.id])).starts_on, null);

  await db.as(admin, () => db.query(`update public.services set duration_minutes=40, price_amount=3000,
    free_cancellation_hours=2, schedule_color='#abcdef' where id = $1`, [pairService]));
  const nextPair = await db.addClass(4, { service: pairService, kind: "pair" });
  assert.deepEqual(await terms(pair), { duration_minutes: 50, free_cancellation_hours: 6, kind: "pair",
    capacity: 2, price_amount: "2500.00", schedule_color: "#123456", booking_policy: "manual" });
  assert.equal((await terms(nextPair)).free_cancellation_hours, 2);
  await db.move(pair, 5 * 60);
  const late = await db.change(secondRequest.id, "cancel", otherClient);
  assert.equal(late.membership_charged, true);
  assert.ok((await db.row("select starts_on from public.memberships where id = $1", [second.id])).starts_on);
  await db.refund(late.id, "Manual booking refund");
  assert.deepEqual(await db.balance(second.id), { remaining: 4, reserved: 0, available: 4 });
  await db.move(pair, -5);
  await db.change(firstRequest.id, "attend");
  assert.deepEqual(await db.balance(first.id), { remaining: 3, reserved: 0, available: 3 });
  assert.ok((await db.row("select starts_on from public.memberships where id = $1", [first.id])).starts_on);

  const freezeClass = await db.addClass(5, { service: pairService, kind: "pair" });
  const freezeRequest = await db.book(freezeClass);
  await db.as(admin, () => db.row(`select public.manage_membership_freeze($1,
    (now() at time zone 'Europe/Belgrade')::date + 5, (now() at time zone 'Europe/Belgrade')::date + 5)`, [first.id]));
  await assert.rejects(approve(freezeRequest, first), { code: "HF001" });

  const single = await db.book(procedure);
  await db.as(admin, () => db.query("update public.services set active = false where id = $1", [procedureService]));
  await assert.rejects(db.book(procedure, otherClient), { code: "HF018" });
  assert.equal((await db.change(single.id, "approve")).membership_id, null);
  await db.move(procedure, -5);
  assert.equal((await db.change(single.id, "attend")).membership_charged, false);

  const privateService = uuid(3, 12);
  await addService(privateService, "individual", 1);
  await db.query("insert into public.trainer_services(trainer_id,service_id,direction) values ($1,$2,'pilates')",
    [uuid(2, 1), privateService]);
  const privatePlan = await createPlan(privateService);
  const privatePass = await issue(privatePlan.id, profile);
  const privateClass = await db.addClass(6, { service: privateService, kind: "individual" });
  const privateRequest = await db.book(privateClass);
  assert.equal(privateRequest.status, "pending");
  await approve(privateRequest, privatePass);
  const privateCancellation = await db.change(privateRequest.id, "cancel", client);
  assert.equal(privateCancellation.late_cancellation, false);
  assert.deepEqual(await db.balance(privatePass.id), { remaining: 4, reserved: 0, available: 4 });
  assert.equal((await db.row("select starts_on from public.memberships where id = $1", [privatePass.id])).starts_on, null);
  assert.deepEqual(await terms(oldClass), oldTerms);
});

test("new pair bookings occupy the entire session and require an explicit, audited settlement", async (t) => {
  const db = await fixture(t);
  const pairService = uuid(3, 1);
  const { id: plan } = await db.as(admin, () => db.row(
    "select public.save_membership_plan('Pair plan',14000,6,30,10,true,array[$1::uuid]) as id", [pairService],
  ));
  const issue = () => db.as(admin, () => db.row(
    "select * from public.issue_studio_membership_from_plan($1,$2,'pilates')", [plan, profile],
  ));
  const pass = await issue();
  const approve = (booking, membership = pass) => db.as(admin, () => db.row(
    "select * from public.change_booking($1,'approve',$2)", [booking.id, membership.id],
  ));
  const settle = (booking, decision, actor = admin) => db.as(actor, () => db.row(
    "select * from public.settle_pair_booking($1,$2)", [booking.id, decision],
  ));
  const balance = (remaining, reserved) => ({ remaining, reserved, available: remaining - reserved });
  const classId = await db.addClass(1, { kind: "pair" });
  const first = await db.as(client, () => db.row("select * from public.create_booking($1,null,'Guest')", [classId]));
  assert.equal(first.status, "pending");
  assert.equal(first.guest_note, "Guest");
  assert.equal(first.seat_units, 2);
  assert.equal(await db.seats(classId), 2);
  await assert.rejects(db.book(classId, otherClient), { code: "23514" });
  assert.equal((await approve(first)).pair_approved_by, admin);
  await assert.rejects(approve(first), { code: "42501" });
  assert.deepEqual(await db.balance(pass.id), balance(6, 1));
  await assert.rejects(settle(first, "charge"), { code: "HF023" });
  await db.move(classId, -5);
  const attended = await db.change(first.id, "attend");
  assert.equal(attended.pair_outcome_by, admin);
  assert.equal(attended.pair_charge_pending, true);
  assert.equal(attended.membership_charged, false);
  assert.deepEqual(await db.balance(pass.id), balance(6, 1));
  assert.equal((await db.row("select starts_on from public.memberships where id = $1", [pass.id])).starts_on, null);
  await assert.rejects(settle(first, "charge", client), { code: "42501" });
  const charge = await settle(first, "charge");
  assert.equal(charge.pair_settled_by, admin);
  assert.equal(charge.membership_charged, true);
  assert.deepEqual(await db.balance(pass.id), balance(5, 0));
  const activation = await db.row("select starts_on, expires_on - starts_on as length from public.memberships where id = $1", [pass.id]);
  assert.deepEqual(activation, { starts_on: charge.pair_charge_on, length: 29 });
  await assert.rejects(settle(first, "charge"), { code: "HF023" });
  assert.equal((await db.refund(first.id, "Studio exception")).refunded_by, admin);
  await assert.rejects(db.refund(first.id, "Duplicate"), { code: "HF007" });
  assert.deepEqual(await db.balance(pass.id), balance(6, 0));

  const freeClass = await db.addClass(2, { kind: "pair" });
  const free = await db.book(freeClass);
  await approve(free);
  const cancelled = await db.change(free.id, "cancel", client);
  assert.equal(cancelled.pair_charge_pending, false);
  assert.equal(await db.seats(freeClass), 0);
  assert.deepEqual(await db.balance(pass.id), balance(6, 0));
  assert.equal((await db.book(freeClass, otherClient)).seat_units, 2);

  const lateClass = await db.addClass(3, { kind: "pair" });
  const late = await db.book(lateClass);
  await approve(late);
  await db.move(lateClass, 30);
  const lateCancelled = await db.change(late.id, "cancel", client);
  assert.equal(lateCancelled.pair_charge_pending, true);
  assert.equal(lateCancelled.membership_charged, false);
  assert.deepEqual(await db.balance(pass.id), balance(6, 1));
  await assert.rejects(db.as(admin, () => db.row(
    "select public.manage_membership_freeze($1,$2::date,$2::date)", [pass.id, lateCancelled.pair_charge_on],
  )), { code: "HF012" });
  await assert.rejects(db.book(lateClass), { code: "23505" });
  await settle(late, "waive");
  assert.deepEqual(await db.balance(pass.id), balance(6, 0));
  assert.equal(await db.seats(lateClass), 0);
  assert.equal((await db.book(lateClass)).seat_units, 2);

  const fresh = await issue();
  const missedClass = await db.addClass(4, { kind: "pair" });
  const missed = await db.book(missedClass);
  await approve(missed, fresh);
  await db.move(missedClass, -120);
  assert.equal((await db.change(missed.id, "no-show")).membership_charged, false);
  assert.deepEqual(await db.balance(fresh.id), balance(6, 1));
  await settle(missed, "charge");
  assert.deepEqual(await db.balance(fresh.id), balance(5, 0));
  assert.ok((await db.row("select starts_on from public.memberships where id = $1", [fresh.id])).starts_on);
  await db.as(admin, () => db.query("update public.classes set status = 'cancelled' where id = $1", [missedClass]));
  assert.deepEqual(await db.balance(fresh.id), balance(5, 0));
  await db.refund(missed.id, "Studio cancelled");
  assert.deepEqual(await db.balance(fresh.id), balance(6, 0));
  const oneOffClass = await db.addClass(5, { kind: "pair" });
  const oneOff = await db.book(oneOffClass);
  assert.equal((await db.change(oneOff.id, "approve")).membership_id, null);
  await db.move(oneOffClass, -5);
  const oneOffAttendance = await db.change(oneOff.id, "attend");
  assert.equal(oneOffAttendance.pair_charge_pending, false);
  await assert.rejects(settle(oneOff, "charge"), { code: "HF023" });
});

test("legacy pair conflicts are preserved and admin-only procedures reject direct client RPCs", async (t) => {
  const db = await fixture(t, { beforeExclusivePairs: true });
  const pair = await db.addClass(1, { kind: "pair" });
  const first = await db.book(pair);
  const second = await db.book(pair, otherClient);
  const procedure = uuid(3, 2);
  const oldBody = uuid(3, 4);
  await db.query(`update public.services set name = jsonb_set(name, '{en}', '"Pressotherapy"') where id = $1`, [procedure]);
  await db.query(`update public.services set name = jsonb_set(name, '{en}', '"Body Roll"') where id = $1`, [oldBody]);
  const sql = readFileSync(resolve(sqlRoot, "diagnostics", "check_legacy_pair_bookings.sql"), "utf8");
  assert.equal((await db.row(sql)).pair_booking_report.conflicting_pairs[0].occupying_bookings, 2);
  await db.migrate(exclusivePairs);
  const { pair_booking_report: report } = await db.row(sql);
  assert.equal(report.conflicting_pairs[0].occupying_bookings, 2);
  assert.equal(report.scheduled_legacy_pairs.some((item) => item.id === pair), true);
  assert.equal(await db.seats(pair), 2);
  assert.equal((await db.row("select active from public.services where id = $1", [oldBody])).active, false);
  await assert.rejects(db.query("update public.services set active = true where id = $1", [oldBody]), { code: "HF025" });
  await assert.rejects(db.change(first.id, "approve"), { code: "HF022" });
  await db.change(second.id, "reject");
  await db.change(first.id, "approve");
  assert.equal(await db.seats(pair), 1);
  await db.change(first.id, "cancel");
  await assert.rejects(db.book(pair), { code: "HF024" });
  await db.query("insert into public.trainer_services(trainer_id, service_id, direction) values ($1,$2,'pilates') on conflict do nothing",
    [uuid(2, 1), procedure]);
  await db.as(admin, () => db.query("update public.services set admin_only = false where id = $1", [procedure]));
  assert.equal((await db.row("select admin_only from public.services where id = $1", [procedure])).admin_only, true);
  const pressSlot = await db.addClass(2, { service: procedure, kind: "procedure", capacity: 1 });
  await assert.rejects(db.book(pressSlot), { code: "HF021" });
  await assert.rejects(db.as(client, () => db.row("select * from public.create_booking($1,null,'Note')", [pressSlot])), { code: "HF021" });
  const adminBooking = await db.as(admin, () => db.row("select * from public.create_booking($1,$2)", [pressSlot, profile]));
  assert.equal(adminBooking.status, "pending");
  assert.equal((await db.change(adminBooking.id, "approve")).membership_id, null);
});

test("studio catalog loads as drafts, avoids duplicates, and deactivates only reviewed IDs", async (t) => {
  const db = await fixture(t);
  const readScript = (file) => readFileSync(resolve(sqlRoot, "catalog", file), "utf8");
  const loadSql = readScript("load_studio_catalog.sql");
  const execute = async (sql, key) => (await db.exec(sql)).flatMap((result) => result.rows).find((row) => key in row)[key];
  const load = (apply = false) => execute(loadSql.replace("false as apply_changes", `${apply} as apply_changes`), "catalog_load_report");
  const preview = await load();
  assert.equal(preview.preflight_ok, true);
  assert.equal(preview.services_created, 0);
  assert.equal(preview.plans_created, 0);
  assert.equal(preview.decisions.length, 13);
  assert.equal(preview.decisions.find((row) => row.code === "pressotherapy").incoming_terms.name.ru, "Прессотерапия");
  const inventory = await db.row(readFileSync(resolve(sqlRoot, "diagnostics", "check_studio_catalog.sql"), "utf8"));
  assert.equal(inventory.studio_catalog_inventory.services.length, 4);

  const existing = uuid(3, 2);
  const duplicate = uuid(3, 3);
  await db.query(`update public.services set name = jsonb_set(name, '{en}', '" SculPT "') where id in ($1,$2)`, [existing, duplicate]);
  const conflict = await load(true);
  assert.equal(conflict.preflight_ok, false);
  assert.equal(conflict.services_created, 0);
  assert.equal(conflict.plans_created, 0);
  await db.query(`update public.services set name = jsonb_set(name, '{en}', '"Legacy facial test"') where id = $1`, [duplicate]);
  const loaded = await load(true);
  assert.equal(loaded.services_created, 6);
  assert.equal(loaded.plans_created, 6);
  const sculpt = loaded.decisions.find((row) => row.code === "sculpt");
  assert.deepEqual(sculpt.candidate_ids, [existing]);
  assert.equal(sculpt.action, "keep_existing");
  const group = loaded.decisions.find((row) => row.code === "fundamentals-plus").proposed_id;
  const groupPlan = loaded.decisions.find((row) => row.code === "group-4").proposed_id;
  const press = loaded.decisions.find((row) => row.code === "pressotherapy").proposed_id;
  assert.equal((await db.row("select admin_only from public.services where id = $1", [press])).admin_only, true);
  assert.equal((await db.query("select id from public.services where price_amount is null and not active and free_cancellation_hours = 6")).rowCount, 6);
  assert.equal((await db.query("select * from public.membership_plan_services")).rowCount, 0);
  assert.equal((await db.query("select * from public.trainer_services where service_id = $1", [group])).rowCount, 0);
  assert.equal((await db.as(client, () => db.query("select id from public.services where id = $1", [group]))).rowCount, 0);
  const issue = () => db.as(admin, () => db.row(
    "select * from public.issue_studio_membership_from_plan($1,$2,'pilates')", [groupPlan, profile],
  ));
  await assert.rejects(issue, { code: "HF010" });
  await db.query("update public.membership_plans set active = true, name = 'Reviewed group plan' where id = $1", [groupPlan]);
  await assert.rejects(issue, { code: "HF011" });
  await db.query("insert into public.membership_plan_services values ($1,$2)", [groupPlan, group]);
  await db.query("insert into public.trainer_services(trainer_id,service_id,direction) values($1,$2,'pilates')", [uuid(2, 1), group]);
  await db.query("update public.services set active = true where id = $1", [group]);
  const pass = await issue();
  const slot = await db.addClass(1, { service: group });
  assert.equal((await db.row("select price_amount from public.classes where id = $1", [slot])).price_amount, null);
  const visit = await db.book(slot);
  assert.equal(visit.membership_id, pass.id);
  assert.equal(visit.status, "confirmed");
  await db.query("update public.services set price_amount = 2000 where id = $1", [group]);
  const repeated = await load(true);
  assert.equal(repeated.services_created, 0);
  assert.equal(repeated.plans_created, 0);
  assert.equal((await db.row("select name from public.membership_plans where id = $1", [groupPlan])).name, "Reviewed group plan");
  assert.equal(Number((await db.row("select price_amount from public.services where id = $1", [group])).price_amount), 2000);
  assert.equal((await db.row("select price_amount from public.classes where id = $1", [slot])).price_amount, null);

  const deactivate = (apply, plan = groupPlan) => execute(readScript("deactivate_catalog_entries.sql")
    .replace("false as apply_changes", `${apply} as apply_changes`)
    .replace("array[]::uuid[] as service_ids", `array['${group}']::uuid[] as service_ids`)
    .replace("array[]::uuid[] as plan_ids", `array['${plan}']::uuid[] as plan_ids`), "catalog_deactivation_report");
  assert.equal((await deactivate(false)).services_disabled, 0);
  assert.equal((await deactivate(true, uuid(9, 1))).preflight_ok, false);
  const result = await deactivate(true);
  assert.equal(result.services_disabled, 1);
  assert.equal(result.plans_disabled, 1);
  assert.equal((await deactivate(true)).services_disabled, 0);
  await assert.rejects(db.book(slot, otherClient), { code: "HF018" });
  await assert.rejects(issue, { code: "HF010" });
  await db.move(slot, -5);
  const attended = await db.change(visit.id, "attend");
  assert.equal(attended.membership_charged, true);
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 0, available: 3 });
  assert.ok((await db.row("select starts_on from public.memberships where id = $1", [pass.id])).starts_on);
  await db.refund(visit.id, "Catalog test");
  assert.deepEqual(await db.balance(pass.id), { remaining: 4, reserved: 0, available: 4 });
});

test("client invitations preserve the card and require its one-time token and fresh matching email proof", async (t) => {
  const db = await fixture(t);
  const invitee = uuid(7, 4);
  const email = "new@example.test";
  await db.query("update auth.users set email = 'admin@example.test' where id = $1", [admin]);
  await db.query("insert into auth.users(id,email) values ($1,$2)", [invitee, email]);
  const { id: card } = await db.as(admin, () => db.row(
    "insert into public.clients(name) values ('New card') returning id",
  ));
  const manage = (action, suppliedEmail, user = admin) => db.as(user, () => db.row(
    "select * from public.manage_studio_client_invitation($1,$2,$3)", [card, action, suppliedEmail ?? null],
  ));
  const status = (id = card) => db.as(admin, () => db.row(
    "select status from public.list_studio_client_access() where client_id = $1", [id],
  )).then((item) => item.status);
  const check = (token, address = email) => db.row(
    "select public.check_studio_client_invitation($1,$2) as allowed", [token, address],
  ).then((item) => item.allowed);
  const claims = (address = email, method = "otp", secondsAgo = 0) => ({
    email: address, amr: [{ method, timestamp: Math.floor(Date.now() / 1000) - secondsAgo }],
  });
  const redeem = (token, user = invitee, proof = claims()) => db.as(user, () => db.row(
    "select public.redeem_studio_client_invitation($1) as id", [token],
  ), proof);
  const slot = await db.addClass(1);
  const booked = await db.as(admin, () => db.row("select * from public.create_booking($1,$2)", [slot, card]));
  const pass = await db.as(admin, () => db.row(`
    select * from public.save_studio_membership(
      'pilates', current_date - 2, current_date + 30, 4,
      p_client_id => $1, p_name => 'Existing pass', p_total => 4
    )
  `, [card]));
  assert.equal(await status(), "not_invited");
  assert.equal(await status(profile), "activated");
  await assert.rejects(manage("issue"), { code: "HF027" });
  await assert.rejects(manage("email", email, otherClient), { code: "42501" });
  await assert.rejects(manage("email", "admin@example.test"), { code: "HF026" });
  await assert.rejects(db.as(admin, () => db.query(
    "update public.clients set auth_user_id = $1 where id = $2", [invitee, card],
  )), { code: "42501" });
  await manage("email", " New@EXAMPLE.test ");
  const first = await manage("issue");
  assert.match(first.token, /^[0-9a-f]{64}$/);
  assert.equal(await status(), "invited");
  assert.equal(await check(first.token), true);
  assert.equal(await check(first.token, "other@example.test"), false);
  const audit = await db.row(`select encode(token_hash,'hex') as digest, expires_at - created_at = interval '48 hours' as ttl
    from harmony_private.client_invitations where client_id = $1`, [card]);
  assert.notEqual(audit.digest, first.token);
  assert.equal(audit.ttl, true);
  await assert.rejects(db.as(otherClient, () => db.query("select * from public.list_studio_client_access()")), { code: "42501" });
  await assert.rejects(db.as(admin, () => db.query("select * from harmony_private.client_invitations")), { code: "42501" });
  await assert.rejects(redeem(first.token), { code: "HF029" });
  await db.query("update auth.users set email_confirmed_at = now() where id = $1", [invitee]);
  await assert.rejects(redeem(first.token, admin, claims("admin@example.test")), { code: "42501" });
  await assert.rejects(redeem(first.token, otherClient), { code: "HF029" });
  await assert.rejects(redeem(first.token, invitee, claims(email, "password")), { code: "HF029" });
  await assert.rejects(redeem(first.token, invitee, claims(email, "otp", 601)), { code: "HF029" });
  await assert.rejects(redeem(first.token, invitee, claims("other@example.test")), { code: "HF029" });
  await db.query("update auth.users set phone = '0123456' where id = $1", [invitee]);
  await assert.rejects(redeem(first.token), { code: "HF029" });
  await db.query("update auth.users set phone = null where id = $1", [invitee]);
  const second = await manage("issue");
  assert.notEqual(second.token, first.token);
  await assert.rejects(redeem(first.token), { code: "HF028" });
  await manage("revoke");
  assert.equal(await status(), "revoked");
  await assert.rejects(redeem(second.token), { code: "HF028" });
  const expired = await manage("issue");
  await db.query("update harmony_private.client_invitations set expires_at = now() - interval '1 second' where client_id = $1 and revoked_at is null", [card]);
  assert.equal(await status(), "expired");
  await assert.rejects(redeem(expired.token), { code: "HF028" });
  const current = await manage("issue");
  await db.query("update public.clients set auth_user_id = $1 where id = $2", [invitee, uuid(1, 2)]);
  await assert.rejects(redeem(current.token), { code: "HF026" });
  await db.query("update public.clients set auth_user_id = null where id = $1", [uuid(1, 2)]);
  assert.equal((await db.as(invitee, () => db.query("select id from public.clients"))).rowCount, 0);
  assert.equal((await redeem(current.token)).id, card);
  await assert.rejects(redeem(current.token), { code: "HF028" });
  assert.equal(await status(), "activated");
  await assert.rejects(manage("issue"), { code: "HF026" });
  assert.deepEqual((await db.as(invitee, () => db.query("select id from public.clients"))).rows, [{ id: card }]);
  assert.deepEqual((await db.as(invitee, () => db.query("select id from public.memberships"))).rows, [{ id: pass.id }]);
  assert.deepEqual((await db.as(invitee, () => db.query("select id from public.bookings"))).rows, [{ id: booked.id }]);
  assert.equal((await db.as(invitee, () => db.row("select public.is_studio_admin() as admin"))).admin, false);
  await assert.rejects(db.as(invitee, () => db.row("select public.load_studio_snapshot(true)")), { code: "42501" });
});

test("schedule generation preserves occurrences, service snapshots and existing client reservations", async (t) => {
  const db = await fixture(t, { recurring: true });
  const { preview_readiness: readiness } = await db.row(readFileSync(resolve(sqlRoot, "diagnostics", "check_preview_readiness.sql"), "utf8"));
  assert.ok(readiness.tables.every((table) => table.present && table.rls_enabled));
  assert.ok(readiness.functions.every((rpc) => rpc.present && rpc.authenticated_execute &&
    rpc.anonymous_execute === rpc.anonymous_allowed));
  assert.equal(readiness.direct_update_client_binding, false);
  assert.equal(readiness.direct_edit_class_start, false);
  assert.equal(readiness.trainer_overlap_constraint, true);
  assert.equal(readiness.template_occurrence_constraint, true);
  const service = uuid(3, 1);
  const trainer = uuid(2, 1);
  await db.query(`update public.services set kind='group', max_capacity=5, booking_policy='membership_auto',
    free_cancellation_hours=6, schedule_color='#ab1234' where id=$1`, [service]);
  const { date, weekday } = await db.row(`select (current_date+80)::text as date,
    extract(isodow from current_date+80)::int as weekday`);
  const createTemplate = (days, time, from, until = null, user = admin, employee = trainer) => db.as(user, () => db.row(
    "select public.save_schedule_template(null,$1,$2,$3::integer[],$4::time,$5::date,$6::date,true) as id",
    [service, employee, days, time, from, until],
  ));
  await assert.rejects(createTemplate([weekday], "10:00", date, null, client), { code: "42501" });
  await assert.rejects(createTemplate([weekday], "10:00", date, null, admin, uuid(2, 3)), { code: "HF030" });
  const { id } = await createTemplate([weekday], "10:00", date);
  assert.equal((await db.as(admin, () => db.row("select id from public.list_schedule_templates()"))).id, id);
  await assert.rejects(db.as(client, () => db.query("select * from public.list_schedule_templates()")), { code: "42501" });
  const preview = (template = id, from = date, weeks = 2, actor = admin) => db.as(actor, () => db.query(
    "select local_date::text, starts_at, status, class_id, revision from public.preview_schedule_template($1,$2,$3)", [template, from, weeks],
  )).then((result) => result.rows);
  const apply = (slots, template = id, from = date, weeks = 2) => db.as(admin, () => db.row(
    "select public.generate_schedule_template($1,$2,$3,$4::jsonb) as created",
    [template, from, weeks, JSON.stringify(Object.fromEntries(slots.map((slot) => [slot.local_date, slot.revision])))],
  ));
  await assert.rejects(preview(id,date,2,client), { code: "42501" });
  assert.equal((await preview(id,date,8)).length, 8);
  const initial = await preview();
  assert.deepEqual(initial.map((slot) => slot.status), ["ready","ready"]);
  assert.equal((await apply([initial[0]])).created, 1);
  await assert.rejects(apply(initial), { code: "HF031" });
  let slots = await preview();
  assert.deepEqual(slots.map((slot) => slot.status), ["existing","ready"]);
  const generatedId = slots[0].class_id;
  const classTerms = () => db.row("select duration_minutes,capacity,free_cancellation_hours,price_amount::text from public.classes where id=$1", [generatedId]);
  const terms = await classTerms();
  assert.equal(terms.capacity, 5);
  assert.equal(terms.free_cancellation_hours, 6);
  await db.query("update public.services set duration_minutes=70,price_amount=5000 where id=$1", [service]);
  assert.deepEqual(await classTerms(), terms);
  await assert.rejects(apply([slots[1]]), { code: "HF031" });
  const addManual = (start, minutes, capacity = 1) => db.as(admin, () => db.query(`
    insert into public.classes(service_id,trainer_id,starts_at,kind,capacity)
    values($1,$2,$3::timestamptz + make_interval(mins=>$4),'group',$5)
  `, [service, trainer, start, minutes, capacity]));
  await assert.rejects(addManual(initial[0].starts_at, terms.duration_minutes - 1), { code: "23P01" });
  await addManual(initial[0].starts_at, terms.duration_minutes);
  slots = await preview();
  await addManual(slots[1].starts_at, 5);
  await assert.rejects(apply([slots[1]]), { code: "HF031" });
  assert.equal((await preview())[1].status, "overlap");
  const snapshot = await db.as(client, () => db.row("select public.load_studio_snapshot(false) as data"));
  assert.ok(snapshot.data.classes.some((slot) => slot.id === generatedId));

  const pass = await db.issue(4, { expires: 100 });
  const booking = await db.book(generatedId);
  assert.equal(booking.membership_id, pass.id);
  const edit = (offset, acknowledgement = null, actor = admin) => db.as(actor, () => db.row(`
    select public.edit_studio_class($1,$2,$3,$4::timestamptz + make_interval(days=>$5),'group',5,$6) as result
  `, [generatedId, service, trainer, initial[0].starts_at, offset, acknowledgement])).then((row) => row.result);
  await assert.rejects(edit(3, null, client), { code: "42501" });
  await assert.rejects(db.as(admin, () => db.query("update public.classes set starts_at=starts_at+interval '1 day' where id=$1", [generatedId])), { code: "42501" });
  const badMove = await edit(45);
  assert.deepEqual(badMove.affected.map((item) => item.id), [booking.id]);
  await assert.rejects(edit(45,badMove.revision), { code: "HF002" });
  const review = await edit(3);
  assert.equal((await edit(4,review.revision)).saved, undefined);
  assert.equal((await edit(3,review.revision)).saved, true);
  assert.deepEqual(await db.balance(pass.id), { remaining: 4, reserved: 1, available: 3 });
  assert.equal((await preview())[0].class_id, generatedId);
  await db.as(admin, () => db.query("update public.classes set status='cancelled' where id=$1", [generatedId]));
  assert.equal((await preview())[0].status, "existing");
  assert.deepEqual(await db.balance(pass.id), { remaining: 4, reserved: 0, available: 4 });
  for (const [kind, capacity, time] of [["pair", 2, "17:00"], ["individual", 1, "19:00"]]) {
    await db.query("update public.services set kind=$2,max_capacity=$3,booking_policy='manual' where id=$1", [service,kind,capacity]);
    const { id: manualTemplate } = await createTemplate([weekday], time, date);
    const [planned] = await preview(manualTemplate,date,1);
    assert.equal((await apply([planned],manualTemplate,date,1)).created, 1);
    const [created] = await preview(manualTemplate,date,1);
    const request = await db.book(created.class_id);
    assert.equal(request.status, "pending");
    assert.equal(request.seat_units, capacity);
    await assert.rejects(db.book(created.class_id, otherClient), { code: "23514" });
  }
  await db.query("update public.services set kind='group',max_capacity=5,booking_policy='membership_auto' where id=$1", [service]);
  const { id: spring } = await createTemplate([7], "02:30", "2030-03-31", "2030-03-31");
  const { id: autumn } = await createTemplate([7], "02:30", "2030-10-27", "2030-10-27");
  assert.equal((await preview(spring, "2030-03-31", 1))[0].status, "invalid_time");
  assert.equal((await preview(autumn, "2030-10-27", 1))[0].status, "invalid_time");
  await db.as(admin, () => db.row(
    "select public.save_schedule_template($1,$2,$3,$4::integer[],'10:00',$5,null,false)", [id,service,trainer,[weekday],date],
  ));
  await assert.rejects(preview(), { code: "HF030" });
  assert.equal((await db.row("select status from public.classes where id=$1", [generatedId])).status, "cancelled");
});

test("schedule rollout reports old overlaps and refuses to rewrite live conflicts", async (t) => {
  const db = await fixture(t, { beforeRecurring: true });
  const first = await db.addClass(1, { day: 80 });
  const second = await db.addClass(2, { day: 80 });
  const overlapSql = readFileSync(resolve(sqlRoot, "diagnostics", "check_trainer_schedule_overlaps.sql"), "utf8");
  const conflicts = (await db.query(overlapSql)).rows;
  assert.ok(conflicts.some((row) => row.first_class_id === first && row.second_class_id === second && row.prevents_migration));
  await assert.rejects(db.migrate(recurringSchedule), { code: "23P01" });
  await db.exec("rollback;");
  assert.equal((await db.row("select count(*)::int as count from public.classes where id in ($1,$2) and status='scheduled'", [first,second])).count, 2);
  await db.query("update public.classes set starts_at = starts_at - interval '1 year' where id in ($1,$2)", [first,second]);
  await db.migrate(recurringSchedule);
  assert.equal((await db.row("select count(*)::int as count from public.classes where id in ($1,$2) and trainer_busy_period is null", [first,second])).count, 2);
  await assert.rejects(db.as(admin, () => db.query(`
    insert into public.classes(trainer_id,service_id,starts_at,kind,capacity)
    select trainer_id,service_id,starts_at,kind,capacity from public.classes where id=$1
  `, [first])), { code: "23P01" });
});

test("automatic confirmation reserves once, cancellation releases, and attendance consumes once", async (t) => {
  const db = await fixture(t);
  const early = await db.addClass(1);
  const later = await db.addClass(2);
  const privateClass = await db.addClass(3, { kind: "individual" });
  const futureGroup = await db.addClass(4);
  const earlyRequest = await db.book(early);
  const laterRequest = await db.book(later);
  const individual = await db.book(privateClass);
  const membership = await db.issue(2);
  assert.deepEqual(await db.balance(membership.id), { remaining: 2, reserved: 2, available: 0 });
  for (const [request, classId] of [[earlyRequest, early], [laterRequest, later]]) {
    assert.deepEqual(await db.row("select status, membership_id from public.bookings where id = $1", [request.id]), {
      status: "confirmed", membership_id: membership.id,
    });
    assert.equal(await db.seats(classId), 1);
  }
  await assert.rejects(db.book(futureGroup), { code: "HF001" });
  await assert.rejects(db.change(earlyRequest.id, "attend", client), { code: "42501" });
  await assert.rejects(db.change(earlyRequest.id, "attend"), { code: "HF005" });
  await db.move(early, -5);
  await db.change(earlyRequest.id, "attend");
  assert.deepEqual(await db.balance(membership.id), { remaining: 1, reserved: 1, available: 0 });
  assert.equal(await db.seats(early), 1);
  await assert.rejects(db.change(earlyRequest.id, "attend"), { code: "42501" });
  await assert.rejects(db.change(earlyRequest.id, "cancel"), { code: "42501" });
  await db.query("update public.bookings set status = 'attended' where id = $1", [earlyRequest.id]);
  assert.deepEqual(await db.balance(membership.id), { remaining: 1, reserved: 1, available: 0 });

  await db.change(laterRequest.id, "cancel", client);
  assert.deepEqual(await db.balance(membership.id), { remaining: 1, reserved: 0, available: 1 });
  assert.equal((await db.change(individual.id, "approve")).membership_id, null);
  await db.move(privateClass, -5);
  assert.equal((await db.change(individual.id, "attend")).membership_id, null);
  const otherGroup = await db.addClass(5);
  const noPass = await db.book(otherGroup, otherClient);
  assert.equal((await db.change(noPass.id, "approve")).membership_id, null);
  await db.move(otherGroup, -5);
  assert.equal((await db.change(noPass.id, "attend")).membership_id, null);
  assert.deepEqual(await db.balance(membership.id), { remaining: 1, reserved: 0, available: 1 });
  assert.equal((await db.book(futureGroup)).status, "confirmed");
  assert.deepEqual(await db.balance(membership.id), { remaining: 1, reserved: 1, available: 0 });
  assert.equal((await db.as(otherClient, () => db.row("select id from public.memberships where id = $1", [membership.id]))), undefined);
});

test("migration settles an old attended hold without changing the available balance", async (t) => {
  const db = await fixture(t, { legacy: true });
  const oldVisit = await db.addClass(1);
  const upcoming = await db.addClass(2);
  const membership = await db.issue(3);
  const attended = await db.book(oldVisit);
  await db.change(attended.id, "attend");
  await db.book(upcoming);
  assert.deepEqual(await db.balance(membership.id), { remaining: 3, reserved: 2, available: 1 });
  await db.migrate(latest);
  assert.deepEqual(await db.balance(membership.id), { remaining: 2, reserved: 1, available: 1 });
  await db.migrate(latest);
  assert.deepEqual(await db.balance(membership.id), { remaining: 2, reserved: 1, available: 1 });
  await db.migrate("20261125000800_harmony_consistent_snapshot.sql");
  await db.migrate(cancellationRules);
  assert.deepEqual(await db.balance(membership.id), { remaining: 2, reserved: 1, available: 1 });
  assert.equal((await db.refund(attended.id, "Legacy attendance exception")).refund_source, "admin");
  assert.deepEqual(await db.balance(membership.id), { remaining: 3, reserved: 1, available: 2 });
  const bookingsBefore = (await db.query("select * from public.bookings order by id")).rows;
  await db.migrate("20261129001000_harmony_membership_catalog.sql");
  assert.deepEqual((await db.query("select * from public.bookings order by id")).rows, bookingsBefore);
  assert.deepEqual(await db.balance(membership.id), { remaining: 3, reserved: 1, available: 2 });
  assert.deepEqual(await db.row("select plan_id, plan_terms from public.memberships where id = $1", [membership.id]),
    { plan_id: null, plan_terms: null });
});

test("period guard repair preserves history and still protects confirmed reservations", async (t) => {
  const db = await fixture(t);
  const pass = await db.issue(4, { starts: -5 });
  const visitedClass = await db.addClass(1);
  const refundedClass = await db.addClass(2);
  const cancelledClass = await db.addClass(3);
  const visited = await db.book(visitedClass);
  const refunded = await db.book(refundedClass);
  const cancelled = await db.book(cancelledClass);
  await db.move(visitedClass, -5);
  await db.move(refundedClass, -5);
  await db.change(visited.id, "attend");
  await db.change(refunded.id, "attend");
  await db.refund(refunded.id, "Test refund");
  await db.change(cancelled.id, "cancel", client);

  const balance = { remaining: 3, reserved: 0, available: 3 };
  assert.deepEqual(await db.balance(pass.id), balance);
  const editExpiry = () => db.as(admin, () => db.row(`
    select saved.* from public.memberships m
    cross join lateral public.save_studio_membership(
      m.direction, m.starts_on, (now() at time zone 'Europe/Belgrade')::date - 2,
      m.remaining_sessions, p_membership_id => m.id
    ) saved where m.id = $1
  `, [pass.id]));
  const legacySql = readFileSync(resolve(sqlRoot, "migrations", "20261124000300_harmony_membership_booking.sql"), "utf8");
  const legacyGuard = legacySql.match(/create function harmony_private\.validate_membership_period\(\)[\s\S]+?\n\$\$;/)[0];
  await db.exec(legacyGuard.replace("create function", "create or replace function"));
  await assert.rejects(editExpiry, { code: "HF002" });

  const diagnostic = readFileSync(resolve(sqlRoot, "diagnostics", "check_membership_period_conflict.sql"), "utf8")
    .replace("67436220-b92a-4179-897c-c40c8470ebbf", profile)
    .replace("date '2026-11-27'", "(now() at time zone 'Europe/Belgrade')::date - 2");
  const { membership_period_report: report } = await db.row(diagnostic);
  const diagnosedPass = report.memberships.find((membership) => membership.id === pass.id);
  assert.equal(diagnosedPass.blockers_with_current_guard, 0);
  assert.equal(diagnosedPass.blockers_with_legacy_guard, 2);
  assert.ok(diagnosedPass.linked_bookings.find((booking) => booking.id === refunded.id).refunded_at);

  const repair = readFileSync(resolve(sqlRoot, "repairs", "restore_membership_period_guard.sql"), "utf8");
  const history = () => db.query("select * from public.bookings where membership_id = $1 order by id", [pass.id]);
  const before = (await history()).rows;
  await db.exec(repair);
  await db.exec(repair);
  const held = await db.book(await db.addClass(4));
  assert.equal(held.status, "confirmed");
  await assert.rejects(editExpiry, { code: "HF002" });
  await db.change(held.id, "cancel", client);
  await editExpiry();
  assert.deepEqual(await db.balance(pass.id), balance);
  assert.deepEqual((await history()).rows.filter((booking) => booking.id !== held.id), before);
});

test("dates and direction scope eligibility and several passes are used in expiry order", async (t) => {
  const db = await fixture(t);
  const noMatching = await db.addClass(4, { day: 2 });
  const exactEnd = await db.addClass(1, { day: 3 });
  const later = await db.addClass(2, { day: 10 });
  const nextNear = await db.addClass(3, { day: 2 });

  await db.issue(2, { direction: "beauty" });
  await db.issue(1, { starts: 20, expires: 25 });
  await db.issue(1, { starts: -5, expires: -1 });
  const request = await db.book(noMatching);
  assert.equal(request.status, "pending");
  await db.change(request.id, "cancel", client);

  const long = await db.issue(2);
  const short = await db.issue(1, { expires: 3 });
  assert.equal((await db.book(later)).membership_id, long.id);
  assert.equal((await db.book(exactEnd)).membership_id, short.id);
  assert.equal((await db.book(nextNear)).membership_id, long.id);
  assert.deepEqual(await db.balance(long.id), { remaining: 2, reserved: 2, available: 0 });
  assert.deepEqual(await db.balance(short.id), { remaining: 1, reserved: 1, available: 0 });
  await assert.rejects(db.book(noMatching), { code: "HF001" });
});

test("Telegram link proofs bind to one recent confirmed client, reject reuse and support unlinking", async (t) => {
  const db = await fixture(t, { recurring: true, telegram: true });
  const secret = Buffer.alloc(32, 7);
  await db.query("insert into harmony_private.telegram_link_config(signing_key) values (decode($1,'hex'))", [secret.toString("hex")]);
  await db.query("update auth.users set email_confirmed_at=now() where id=$1 or id=$2", [client, otherClient]);
  const issued = Math.floor(Date.now() / 1000);
  const password = { amr: [{ method: "password", timestamp: issued }] };
  const makeProof = (user, digit, id = "42000", date = issued) => {
    const fingerprint = digit.repeat(64);
    const sig = createHmac("sha256", secret).update(`harmony-telegram-link-v1:${user}:${id}:${date}:${fingerprint}`).digest("hex");
    return [id, date, fingerprint, sig];
  };
  const link = (user, proof, claims = password) => db.as(user, () =>
    db.query("select public.link_studio_telegram($1,$2,$3,$4)", proof), claims);
  const status = (user, adminView = false) => db.as(user, async () =>
    (await db.query("select * from public.list_studio_telegram_status($1)", [adminView])).rows);
  const proof = makeProof(client, "a");
  await assert.rejects(link(client, proof, { amr: [{ method: "password", timestamp: issued - 601 }] }), { code: "HF036" });
  await assert.rejects(link(client, proof, { amr: [{ method: "otp", timestamp: issued }] }), { code: "HF036" });
  await assert.rejects(link(admin, makeProof(admin, "a")), { code: "42501" });
  await assert.rejects(link(otherClient, proof), { code: "HF037" });
  await assert.rejects(link(client, ["42001", ...proof.slice(1)]), { code: "HF037" });
  await assert.rejects(link(client, makeProof(client, "c", "42000", issued - 301)), { code: "HF037" });
  await db.query("update auth.users set email_confirmed_at=null where id=$1", [client]);
  await assert.rejects(link(client, proof), { code: "42501" });
  await db.query("update auth.users set email_confirmed_at=now() where id=$1", [client]);
  await link(client, proof);
  assert.deepEqual(await status(client), [{ client_id: profile, linked: true }]);
  assert.deepEqual(await status(otherClient), [{ client_id: uuid(1, 3), linked: false }]);
  assert((await status(admin, true)).some((row) => row.client_id === profile && row.linked));
  await assert.rejects(status(otherClient, true), { code: "42501" });
  await assert.rejects(link(otherClient, makeProof(otherClient, "a")), { code: "HF037" });
  await assert.rejects(link(otherClient, makeProof(otherClient, "b")), { code: "HF038" });
  await assert.rejects(link(client, makeProof(client, "d", "42002")), { code: "HF038" });
  await assert.rejects(db.as(client, () => db.query("select * from harmony_private.telegram_link_config")), { code: "42501" });
  await assert.rejects(db.as(client, () => db.query("select * from harmony_private.telegram_links")), { code: "42501" });
  assert.equal((await db.row("select has_function_privilege('anon', 'public.link_studio_telegram(bigint,bigint,text,text)', 'execute') as allowed")).allowed, false);
  await assert.rejects(db.as(client, () => db.query("select public.unlink_studio_telegram()")), { code: "HF036" });
  await db.as(otherClient, () => db.query("select public.unlink_studio_telegram()"), password);
  assert.equal((await status(client))[0].linked, true);
  await db.as(client, () => db.query("select public.unlink_studio_telegram()"), password);
  assert.equal((await status(client))[0].linked, false);
  await assert.rejects(link(client, proof), { code: "HF037" });
  await link(otherClient, makeProof(otherClient, "b"));
  assert.equal((await status(otherClient))[0].linked, true);
  assert.equal((await db.row("select count(*)::int as count from harmony_private.telegram_links")).count, 2);
});

test("client and CRM snapshots respect RLS and include schedules beyond the PostgREST row limit", async (t) => {
  const db = await fixture(t);
  const session = await db.addClass(1, { capacity: 2 });
  const own = await db.book(session);
  const foreign = await db.book(session, otherClient);
  const pass = await db.issue(1);

  await db.query(`
    insert into public.classes(trainer_id, service_id, starts_at, kind, capacity)
    select $1, $2, now() + interval '3 days' + item * interval '1 minute', 'group', 2
    from generate_series(1, 1050) item
  `, [uuid(2, 1), uuid(3, 1)]);

  const snapshot = (user, adminView) => db.as(user, () => db.row(
    "select public.load_studio_snapshot($1) as snapshot", [adminView],
  )).then((record) => record.snapshot);
  const clientData = await snapshot(client, false);
  assert.equal(clientData.client_id, profile);
  assert(clientData.classes.length > 1000);
  assert.deepEqual(clientData.bookings.map((booking) => booking.id), [own.id]);
  assert(clientData.memberships.some((membership) => membership.id === pass.id && membership.reserved_sessions === 1));
  assert.deepEqual(clientData.assignments, []);
  assert.equal(clientData.classes.find((slot) => slot.id === session).occupied_seats, 2);
  assert.equal((await db.row("select has_function_privilege('anon', 'public.load_studio_snapshot(boolean)', 'execute') as allowed")).allowed, false);
  assert.equal((await db.row("select count(*)::int as count from pg_class where relrowsecurity and oid in ('public.clients'::regclass, 'public.trainers'::regclass, 'public.services'::regclass, 'public.trainer_services'::regclass, 'public.classes'::regclass, 'public.bookings'::regclass, 'public.memberships'::regclass)")).count, 7);
  await assert.rejects(snapshot(client, true), { code: "42501" });
  await assert.rejects(db.as(client, () => db.query("select user_id from harmony_private.admin_users")), { code: "42501" });
  assert.equal((await db.as(client, () => db.query("update public.classes set status = 'cancelled' where id = $1 returning id", [session]))).rowCount, 0);
  for (const action of ["approve", "reject", "cancel", "attend"]) {
    await assert.rejects(db.change(foreign.id, action, client), { code: "42501" });
  }
  await assert.rejects(db.as(client, () => db.query(
    "select public.create_booking($1, $2)", [session, uuid(1, 3)],
  )), { code: "42501" });
  await assert.rejects(db.as(otherClient, () => db.query(`
    select public.save_studio_membership('pilates', current_date, current_date + 20, 0, p_membership_id => $1)
  `, [pass.id])), { code: "42501" });
  await assert.rejects(db.as(otherClient, () => db.query("update public.memberships set remaining_sessions = 0 where id = $1", [pass.id])), { code: "42501" });
  await assert.rejects(db.as(client, () => db.query("update public.bookings set status = 'confirmed' where id = $1", [own.id])), { code: "42501" });
  const crmData = await snapshot(admin, true);
  assert(crmData.bookings.some((booking) => booking.id === foreign.id));
  assert(crmData.assignments.length > 0);
});

test("a future pass covers direct bookings and automatically confirms requests only inside its dates", async (t) => {
  const db = await fixture(t);
  const firstDay = await db.addClass(1, { day: 4 });
  const lastDay = await db.addClass(2, { day: 5 });
  const outside = await db.addClass(3, { day: 3 });
  const firstRequest = await db.book(firstDay);
  const outsideRequest = await db.book(outside);
  assert.equal(firstRequest.status, "pending");
  const pass = await db.issue(2, { starts: 4, expires: 5 });
  assert.equal(pass.reserved_sessions, 1);
  assert.equal((await db.row("select status from public.bookings where id = $1", [firstRequest.id])).status, "confirmed");
  assert.equal((await db.row("select status from public.bookings where id = $1", [outsideRequest.id])).status, "pending");
  assert.equal(await db.seats(firstDay), 1);
  const direct = await db.book(lastDay);
  assert.equal(direct.status, "confirmed");
  assert.equal(direct.membership_id, pass.id);
  assert.deepEqual(await db.balance(pass.id), { remaining: 2, reserved: 2, available: 0 });
});

test("CRM can approve during the class, attendance starts with the class, and no-show waits for its end", async (t) => {
  const db = await fixture(t);
  const ongoing = await db.addClass(1);
  const ended = await db.addClass(2);
  const request = await db.book(ongoing, otherClient);
  const expired = await db.book(ended, otherClient);
  await db.move(ongoing, -5);
  await db.move(ended, -60);
  await assert.rejects(db.book(ongoing), { code: "HF003" });
  assert.equal((await db.change(request.id, "approve")).status, "confirmed");
  await assert.rejects(db.change(request.id, "no-show"), { code: "HF006" });
  assert.equal((await db.change(request.id, "attend")).status, "attended");
  await assert.rejects(db.change(expired.id, "approve"), { code: "HF004" });
  assert.equal((await db.change(expired.id, "reject")).status, "rejected");
});

test("free cancellation releases a hold while late cancellation and no-show charge once", async (t) => {
  const db = await fixture(t);
  const settings = () => db.as(client, () => db.row("select free_cancellation_hours as hours from public.studio_settings"));
  assert.equal((await settings()).hours, 12);
  assert.equal((await db.as(client, () => db.query("update public.studio_settings set free_cancellation_hours = 0"))).rowCount, 0);
  await db.as(admin, () => db.query("update public.studio_settings set free_cancellation_hours = 4"));
  assert.equal((await settings()).hours, 4);
  const pass = await db.issue(3);
  const freeClass = await db.addClass(1);
  const lateClass = await db.addClass(2);
  const missedClass = await db.addClass(3);
  await db.move(freeClass, 241);
  await db.move(lateClass, 239);
  const free = await db.book(freeClass);
  const late = await db.book(lateClass);
  const missed = await db.book(missedClass);
  const freeResult = await db.change(free.id, "cancel", client);
  assert.equal(freeResult.late_cancellation, false);
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 2, available: 1 });
  const lateResult = await db.change(late.id, "cancel", client);
  assert.equal(lateResult.late_cancellation, true);
  assert.equal(lateResult.membership_charged, true);
  assert.deepEqual(await db.balance(pass.id), { remaining: 2, reserved: 1, available: 1 });
  await db.move(missedClass, -60);
  await assert.rejects(db.change(missed.id, "no-show", client), { code: "42501" });
  const missedResult = await db.change(missed.id, "no-show");
  assert.equal(missedResult.status, "no_show");
  assert.equal(missedResult.membership_charged, true);
  await assert.rejects(db.change(missed.id, "no-show"), { code: "42501" });
  await assert.rejects(db.change(missed.id, "attend"), { code: "42501" });
  assert.deepEqual(await db.balance(pass.id), { remaining: 1, reserved: 0, available: 1 });
  assert.equal(await db.seats(missedClass), 1);
  await db.as(admin, () => db.query("update public.classes set status = 'cancelled' where id = $1", [missedClass]));
  assert.deepEqual(await db.row("select status, refund_source from public.bookings where id = $1", [missed.id]),
    { status: "no_show", refund_source: "class" });
  assert.deepEqual(await db.balance(pass.id), { remaining: 2, reserved: 0, available: 2 });
});

test("an admin refund requires a reason and studio cancellation refunds only unsettled charges", async (t) => {
  const db = await fixture(t);
  const pass = await db.issue(3);
  const session = await db.addClass(1, { capacity: 1 });
  await db.move(session, 60);
  const first = await db.book(session);
  const firstCharge = await db.change(first.id, "cancel");
  assert.equal(firstCharge.membership_charged, true);
  await assert.rejects(db.refund(first.id, "Exception", client), { code: "42501" });
  await assert.rejects(db.refund(first.id, "  "), { code: "HF009" });
  const manual = await db.refund(first.id, "  Test exception  ");
  assert.equal(manual.refund_source, "admin");
  assert.equal(manual.refund_reason, "Test exception");
  await assert.rejects(db.refund(first.id, "Duplicate"), { code: "HF007" });

  const second = await db.book(session);
  await db.change(second.id, "cancel", client);
  const third = await db.book(session);
  assert.deepEqual(await db.balance(pass.id), { remaining: 2, reserved: 1, available: 1 });
  const studio = (status) => db.as(admin, () => db.query("update public.classes set status = $1 where id = $2", [status, session]));
  await studio("cancelled");
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 0, available: 3 });
  assert.equal((await db.row("select refund_source from public.bookings where id = $1", [first.id])).refund_source, "admin");
  assert.equal((await db.row("select refund_source from public.bookings where id = $1", [second.id])).refund_source, "class");
  assert.equal((await db.row("select cancellation_source from public.bookings where id = $1", [third.id])).cancellation_source, "class");
  await assert.rejects(db.refund(second.id, "Already returned"), { code: "HF007" });
  await studio("scheduled");
  await studio("cancelled");
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 0, available: 3 });

  const conflicting = await db.addClass(2);
  await db.move(conflicting, 60);
  const charge = await db.book(conflicting);
  await db.change(charge.id, "cancel", client);
  const stillConfirmed = await db.book(conflicting);
  await db.as(admin, () => db.query(`
    select public.save_studio_membership('pilates', current_date - 2, current_date + 30, 3, p_membership_id => $1)
  `, [pass.id]));
  await assert.rejects(db.as(admin, () => db.query("update public.classes set status = 'cancelled' where id = $1", [conflicting])),
    { code: "HF008" });
  assert.equal((await db.row("select status from public.classes where id = $1", [conflicting])).status, "scheduled");
  assert.equal((await db.row("select refunded_at from public.bookings where id = $1", [charge.id])).refunded_at, null);
  assert.equal((await db.row("select status from public.bookings where id = $1", [stillConfirmed.id])).status, "confirmed");
  assert.deepEqual(await db.balance(pass.id), { remaining: 3, reserved: 1, available: 2 });
});
