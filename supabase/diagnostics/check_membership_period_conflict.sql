-- Read-only. Simulate changing the expiry without changing start date or direction.
with settings as (
  select '67436220-b92a-4179-897c-c40c8470ebbf'::uuid as client_id,
         date '2026-11-27' as proposed_expires_on
), memberships as (
  select m.id, m.name, m.direction, m.starts_on, m.expires_on, m.remaining_sessions,
         m.reserved_sessions, to_jsonb(m) ->> 'plan_id' as plan_id
  from public.memberships m join settings x on m.client_id = x.client_id
), linked as (
  select b.id, b.membership_id, b.status, c.id as class_id, c.status as class_status,
         c.starts_at, d.class_date, s.direction as service_direction,
         to_jsonb(b) ->> 'refunded_at' as refunded_at,
         to_jsonb(b) ->> 'membership_charged' as membership_charged,
         not harmony_private.membership_covers_class(m.direction, m.starts_on, x.proposed_expires_on,
           s.direction, d.class_date) as outside_proposed_period_or_direction
  from public.bookings b
  join memberships m on m.id = b.membership_id
  join public.classes c on c.id = b.class_id
  join public.services s on s.id = c.service_id
  cross join settings x
  cross join lateral (select (c.starts_at at time zone 'Europe/Belgrade')::date as class_date) d
), summary as (
  select m.*, x.proposed_expires_on,
         x.proposed_expires_on < m.starts_on as proposed_end_before_start,
         (select count(*) from linked b where b.membership_id = m.id and b.status = 'confirmed') as confirmed_count,
         (select count(*) from linked b where b.membership_id = m.id and b.status = 'confirmed'
           and b.outside_proposed_period_or_direction) as blockers_with_current_guard,
         (select count(*) from linked b where b.membership_id = m.id and b.status in ('confirmed','attended')
           and b.outside_proposed_period_or_direction) as blockers_with_legacy_guard,
         coalesce((select jsonb_agg(to_jsonb(b) order by b.starts_at,b.id)
           from linked b where b.membership_id = m.id), '[]'::jsonb) as linked_bookings
  from memberships m cross join settings x
), live_triggers as (
  select trigger.tgname as name, trigger.tgenabled::text as enabled,
         pg_get_triggerdef(trigger.oid) as trigger_definition,
         pg_get_functiondef(trigger.tgfoid) as function_definition
  from pg_catalog.pg_trigger trigger
  where trigger.tgrelid = 'public.memberships'::regclass and not trigger.tgisinternal
)
select jsonb_build_object(
  'client_id', x.client_id,
  'membership_update_triggers', coalesce((select jsonb_agg(to_jsonb(t) order by t.name) from live_triggers t), '[]'::jsonb),
  'catalog_update_function_installed',
  to_regprocedure('harmony_private.save_studio_membership(text,date,date,integer,uuid,uuid,text,integer,uuid)') is not null,
  'memberships', coalesce((select jsonb_agg(to_jsonb(m) order by m.name,m.id) from summary m), '[]'::jsonb)
) as membership_period_report
from settings x;
