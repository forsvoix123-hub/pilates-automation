-- Read-only. Run before or after migration 014. Results contain IDs, not contact details.
with conflicting_pairs as (
  select c.id as class_id, c.status as class_status,
         c.starts_at at time zone 'Europe/Belgrade' as studio_start,
         c.occupied_seats, s.name ->> 'ru' as service,
         count(*) as occupying_bookings,
         jsonb_agg(jsonb_build_object(
           'booking_id', b.id, 'client_id', b.client_id, 'status', b.status,
           'membership_id', b.membership_id, 'charged', b.membership_charged,
           'refunded_at', b.refunded_at,
           'seat_units', coalesce((to_jsonb(b) ->> 'seat_units')::int, 1),
           'awaiting_settlement', coalesce((to_jsonb(b) ->> 'pair_charge_pending')::boolean, false)
         ) order by b.created_at, b.id) as bookings
  from public.classes c
  join public.services s on s.id = c.service_id
  join public.bookings b on b.class_id = c.id
    and (b.status in ('pending','confirmed','attended','no_show')
      or coalesce((to_jsonb(b) ->> 'pair_charge_pending')::boolean, false))
    and coalesce((to_jsonb(b) ->> 'seat_units')::int, 1) = 1
  where c.kind = 'pair'
  group by c.id, s.id
  having count(*) > 1
), relevant_services as (
  select s.id, s.name, s.active, coalesce((to_jsonb(s) ->> 'admin_only')::boolean, false) as admin_only
  from public.services s
  where exists (select 1 from jsonb_each_text(s.name) n where lower(btrim(n.value)) in (
    'body roll', 'bodyroll', 'bodi rol', U&'\0431\043E\0434\0438 \0440\043E\043B\043B',
    'pressotherapy', 'presotherapy', 'presoterapija', 'pressoterapija',
    U&'\043F\0440\0435\0441\0441\043E\0442\0435\0440\0430\043F\0438\044F'))
), scheduled_legacy_pairs as (
  select c.id, c.starts_at at time zone 'Europe/Belgrade' as studio_start, c.price_amount, c.currency
  from public.classes c where c.kind = 'pair' and c.status = 'scheduled' and c.starts_at > clock_timestamp()
    and coalesce((to_jsonb(c) ->> 'legacy_pair_price')::boolean, true)
)
select jsonb_build_object(
  'conflicting_pairs', coalesce((select jsonb_agg(to_jsonb(p) order by p.studio_start) from conflicting_pairs p), '[]'::jsonb),
  'scheduled_legacy_pairs', coalesce((select jsonb_agg(to_jsonb(p) order by p.studio_start) from scheduled_legacy_pairs p), '[]'::jsonb),
  'relevant_services', coalesce((select jsonb_agg(to_jsonb(s) order by s.id) from relevant_services s), '[]'::jsonb)
) as pair_booking_report;
