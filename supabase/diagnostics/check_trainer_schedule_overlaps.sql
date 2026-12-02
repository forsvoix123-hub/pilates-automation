-- Read only. Run before migration 017.
with sessions as (
  select id, trainer_id, starts_at, starts_at + make_interval(mins => duration_minutes) as ends_at
  from public.classes where status = 'scheduled'
)
select a.trainer_id, t.name as trainer, a.id as first_class_id, b.id as second_class_id,
  a.starts_at at time zone 'Europe/Belgrade' as first_start,
  a.ends_at at time zone 'Europe/Belgrade' as first_end,
  b.starts_at at time zone 'Europe/Belgrade' as second_start,
  b.ends_at at time zone 'Europe/Belgrade' as second_end,
  least(a.ends_at, b.ends_at) > statement_timestamp() as prevents_migration,
  (select count(*) from public.bookings where class_id = a.id and status in ('pending','confirmed')) as first_active_bookings,
  (select count(*) from public.bookings where class_id = b.id and status in ('pending','confirmed')) as second_active_bookings
from sessions a join sessions b on b.trainer_id = a.trainer_id and b.id > a.id
  and a.starts_at < b.ends_at and b.starts_at < a.ends_at
join public.trainers t on t.id = a.trainer_id
order by a.starts_at, b.starts_at, a.id, b.id;
