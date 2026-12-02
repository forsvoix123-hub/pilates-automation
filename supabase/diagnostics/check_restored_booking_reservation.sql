-- Read only. Run in harmony-family-test first. Change inputs to inspect another booking.
with input as (
  select 'Тестовый Клиент'::text as client_name, 'Anna'::text as trainer_name,
    'Пилатес на реформере'::text as service_name,
    timestamp '2026-12-06 13:00:00' at time zone 'Europe/Belgrade' as starts_at
), matches as (
  select b.id as booking_id, b.client_id, b.membership_id, b.status as booking_status, b.created_at,
    b.membership_charged, b.pair_charge_pending, c.id as class_id, c.kind, c.status as class_status,
    c.service_id, c.booking_policy, c.occupied_seats, c.capacity, s.direction as service_direction,
    (c.starts_at at time zone 'Europe/Belgrade')::date as class_date,
    b.membership_id is not null and (b.status = 'confirmed' or b.pair_charge_pending) as booking_should_hold
  from input x join public.classes c on c.starts_at = x.starts_at
  join public.services s on s.id = c.service_id and s.name ->> 'ru' = x.service_name
  join public.trainers t on t.id = c.trainer_id and t.name = x.trainer_name
  join public.bookings b on b.class_id = c.id
  join public.clients cl on cl.id = b.client_id and cl.name = x.client_name
), checks as (
  select x.booking_id, m.id as membership_id, m.name, m.direction, m.auto_activation,
    m.starts_on, m.expires_on, m.remaining_sessions, m.reserved_sessions,
    m.remaining_sessions - m.reserved_sessions as available_now,
    holds.expected_reserved, m.reserved_sessions - holds.expected_reserved as reserve_difference,
    m.id = x.membership_id as linked_to_booking,
    case when m.id = x.membership_id and x.booking_should_hold then 1 else 0 end as expected_hold_from_this_booking,
    coalesce(m.direction = x.service_direction, false) as direction_matches,
    harmony_private.plan_allows_service(m.plan_terms, x.service_id) as service_allowed,
    (m.starts_on is null or m.starts_on <= x.class_date)
      and (m.expires_on is null or m.expires_on >= x.class_date) as date_covered,
    harmony_private.membership_is_frozen(m.id, x.class_date) as frozen_on_class_date
  from matches x join public.memberships m on m.client_id = x.client_id
  cross join lateral (
    select count(*) as expected_reserved from public.bookings b
    where b.membership_id = m.id and (b.status = 'confirmed' or b.pair_charge_pending)
  ) holds
), reasons as (
  select c.*, c.available_now + c.expected_hold_from_this_booking as available_without_this_booking,
    case
      when not c.direction_matches then 'direction_mismatch'
      when not c.service_allowed then 'service_not_allowed'
      when not c.date_covered then 'date_not_covered'
      when c.frozen_on_class_date then 'frozen_on_class_date'
      when c.available_now + c.expected_hold_from_this_booking <= 0 then 'no_available_sessions'
      else 'eligible_on_reconstructed_snapshot'
    end as eligibility_reason
  from checks c
)
select jsonb_build_object(
  'matched_bookings', (select count(*) from matches),
  'bookings', coalesce((
    select jsonb_agg(to_jsonb(x) || jsonb_build_object(
      'first_eligible_if_auto_now', case when x.booking_policy = 'membership_auto' then (
        select r.membership_id from reasons r
        where r.booking_id = x.booking_id and r.eligibility_reason = 'eligible_on_reconstructed_snapshot'
        order by r.expires_on nulls last, r.membership_id limit 1
      ) end,
      'memberships', coalesce((
        select jsonb_agg(to_jsonb(r) - 'booking_id' order by r.expires_on nulls last, r.membership_id)
        from reasons r where r.booking_id = x.booking_id
      ), '[]'::jsonb)
    ) order by x.created_at desc, x.booking_id) from matches x
  ), '[]'::jsonb),
  'deployed_picker', pg_get_functiondef(to_regprocedure('harmony_private.group_membership(uuid,uuid,boolean)')),
  'booking_triggers', (select jsonb_agg(jsonb_build_object('name', t.tgname, 'enabled', t.tgenabled,
    'function', t.tgfoid::regprocedure::text, 'definition_hash', md5(pg_get_functiondef(t.tgfoid))) order by t.tgname)
    from pg_trigger t where t.tgrelid = 'public.bookings'::regclass and not t.tgisinternal)
) as booking_reservation_report;
