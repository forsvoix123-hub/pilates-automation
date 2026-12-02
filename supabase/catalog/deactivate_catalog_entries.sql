-- List reviewed UUIDs explicitly. Preview is the default.
begin;
lock table public.services, public.membership_plans in share row exclusive mode;

with settings as (
  select false as apply_changes,
    array[]::uuid[] as service_ids,
    array[]::uuid[] as plan_ids
), requested as (
  select 'service' as entity, id from settings cross join lateral unnest(service_ids) id
  union
  select 'plan', id from settings cross join lateral unnest(plan_ids) id
), review as (
  select r.entity, r.id, s.id is not null as found, s.name, s.active,
    (select count(*) from public.classes c where c.service_id = s.id and c.status = 'scheduled'
      and c.starts_at > clock_timestamp()) as future_classes,
    (select count(*) from public.bookings b join public.classes c on c.id = b.class_id
      where c.service_id = s.id) as booking_history,
    null::bigint as issued_memberships
  from requested r left join public.services s on s.id = r.id where r.entity = 'service'
  union all
  select r.entity, r.id, p.id is not null, to_jsonb(p.name), p.active, null, null,
    (select count(*) from public.memberships m where m.plan_id = p.id)
  from requested r left join public.membership_plans p on p.id = r.id where r.entity = 'plan'
), preflight as (
  select x.apply_changes, not exists (select 1 from review where not found) as ok from settings x
), changed_services as (
  update public.services s set active = false
  from requested r cross join preflight p
  where p.apply_changes and p.ok and r.entity = 'service' and s.id = r.id and s.active
  returning s.id
), changed_plans as (
  update public.membership_plans m set active = false
  from requested r cross join preflight p
  where p.apply_changes and p.ok and r.entity = 'plan' and m.id = r.id and m.active
  returning m.id
)
select jsonb_build_object(
  'apply_requested', p.apply_changes, 'preflight_ok', p.ok, 'applied', p.apply_changes and p.ok,
  'services_disabled', (select count(*) from changed_services),
  'plans_disabled', (select count(*) from changed_plans),
  'decisions', coalesce((select jsonb_agg(to_jsonb(r) order by r.entity, r.id) from review r), '[]'::jsonb)
) as catalog_deactivation_report
from preflight p;

commit;
