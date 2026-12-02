-- Read-only catalog inventory. No client profile data is selected.
with service_inventory as (
  select s.id, s.direction, s.name, s.description, s.active, s.price_amount, s.currency,
    s.kind, s.duration_minutes, s.max_capacity, s.schedule_color, s.booking_policy,
    s.free_cancellation_hours, s.admin_only,
    array(select ts.trainer_id from public.trainer_services ts join public.trainers t on t.id = ts.trainer_id
      where ts.service_id = s.id and ts.active and t.active order by ts.trainer_id) as active_trainer_ids,
    array(select ps.plan_id from public.membership_plan_services ps
      where ps.service_id = s.id order by ps.plan_id) as linked_plan_ids,
    (select count(*) from public.classes c where c.service_id = s.id) as class_count,
    (select count(*) from public.classes c where c.service_id = s.id
      and c.status = 'scheduled' and c.starts_at > clock_timestamp()) as future_class_count,
    (select count(*) from public.bookings b join public.classes c on c.id = b.class_id
      where c.service_id = s.id) as booking_history_count
  from public.services s
), plan_inventory as (
  select p.*, array(select ps.service_id from public.membership_plan_services ps
    where ps.plan_id = p.id order by ps.service_id) as linked_service_ids,
    (select count(*) from public.memberships m where m.plan_id = p.id) as issued_membership_count
  from public.membership_plans p
)
select jsonb_build_object(
  'services', coalesce((select jsonb_agg(to_jsonb(s) order by s.name ->> 'ru', s.id) from service_inventory s), '[]'::jsonb),
  'plans', coalesce((select jsonb_agg(to_jsonb(p) order by p.name, p.id) from plan_inventory p), '[]'::jsonb)
) as studio_catalog_inventory;
