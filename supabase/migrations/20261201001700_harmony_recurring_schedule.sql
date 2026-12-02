begin;

create extension if not exists btree_gist;

create table harmony_private.schedule_templates (
  id uuid primary key default gen_random_uuid(),
  service_id uuid not null references public.services(id),
  trainer_id uuid not null references public.trainers(id),
  weekdays integer[] not null check (cardinality(weekdays) between 1 and 7 and weekdays <@ array[1,2,3,4,5,6,7]),
  local_time time not null check (local_time < time '24:00' and extract(second from local_time) = 0),
  starts_on date not null check (isfinite(starts_on)),
  ends_on date check (ends_on >= starts_on and isfinite(ends_on)),
  active boolean not null default true
);
alter table harmony_private.schedule_templates enable row level security;
revoke all on harmony_private.schedule_templates from public, anon, authenticated;

alter table public.classes
  add column template_id uuid references harmony_private.schedule_templates(id),
  add column template_date date,
  add column trainer_busy_period tstzrange,
  add constraint classes_occurrence_fields check ((template_id is null) = (template_date is null)),
  add constraint classes_template_occurrence_unique unique (template_id, template_date);

-- Keep historical conflicts untouched. The constraint protects all live
-- intervals at rollout and every new or rescheduled interval afterwards.
update public.classes set trainer_busy_period = tstzrange(starts_at, starts_at + make_interval(mins => duration_minutes), '[)')
where status = 'scheduled' and starts_at + make_interval(mins => duration_minutes) > statement_timestamp();

do $$
begin
  if exists (select 1 from public.classes a join public.classes b
    on a.id < b.id and a.trainer_id = b.trainer_id and a.trainer_busy_period && b.trainer_busy_period) then
    raise exception 'Existing trainer overlap: run check_trainer_schedule_overlaps.sql first' using errcode = '23P01';
  end if;
end;
$$;

alter table public.classes add constraint classes_trainer_no_overlap
exclude using gist (trainer_id with =, trainer_busy_period with &&)
where (trainer_busy_period is not null);

create function harmony_private.set_class_busy_period()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if (new.template_id, new.template_date) is distinct from (old.template_id, old.template_date) then
      raise exception 'Occurrence identity is immutable' using errcode = '23514';
    end if;
    if (new.starts_at, new.duration_minutes, new.trainer_id, new.status) is not distinct from
       (old.starts_at, old.duration_minutes, old.trainer_id, old.status) then
      return new;
    end if;
  end if;
  new.trainer_busy_period := case when new.status = 'scheduled' then
    tstzrange(new.starts_at, new.starts_at + make_interval(mins => new.duration_minutes), '[)') end;
  -- Existing archived overlaps are left alone, but a backdated edit or
  -- insert must not add a new conflict to the archive.
  if lower(new.trainer_busy_period) < statement_timestamp() and exists (
    select 1 from public.classes c where c.id <> new.id and c.trainer_id=new.trainer_id
      and c.status='scheduled' and c.trainer_busy_period is null
      and new.trainer_busy_period && tstzrange(c.starts_at,c.starts_at+make_interval(mins => c.duration_minutes),'[)')
  ) then
    raise exception 'Trainer already has an archived class in this interval' using errcode = '23P01';
  end if;
  return new;
end;
$$;
revoke all on function harmony_private.set_class_busy_period() from public, anon, authenticated;
-- Run after classes_snapshot_service, which sets the captured duration.
create trigger zz_classes_busy_period
before insert or update of starts_at, trainer_id, service_id, kind, duration_minutes, status, template_id, template_date
on public.classes for each row execute function harmony_private.set_class_busy_period();

create function harmony_private.belgrade_class_start(p_day date, p_time time)
returns timestamptz language sql stable set search_path = ''
as $$
  with wall as (select p_day + p_time as local_start),
  offsets as (
    select distinct (sample at time zone 'Europe/Belgrade') - (sample at time zone 'UTC') as utc_offset
    from wall, lateral (values
      ((local_start - interval '1 day') at time zone 'UTC'),
      ((local_start + interval '1 day') at time zone 'UTC')
    ) sampled(sample)
  ), candidates as (
    select (local_start - utc_offset) at time zone 'UTC' as starts_at, local_start
    from wall cross join offsets
  )
  select case when count(*) = 1 then min(starts_at) end
  from candidates where starts_at at time zone 'Europe/Belgrade' = local_start;
$$;
revoke all on function harmony_private.belgrade_class_start(date,time) from public, anon, authenticated;

create function public.list_schedule_templates()
returns table (id uuid, service_id uuid, trainer_id uuid, weekdays integer[], local_time time,
  starts_on date, ends_on date, active boolean) language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Schedule administration required' using errcode = '42501';
  end if;
  return query select t.id,t.service_id,t.trainer_id,t.weekdays,t.local_time,t.starts_on,t.ends_on,t.active
  from harmony_private.schedule_templates t order by t.active desc, t.starts_on, t.local_time, t.id;
end;
$$;

create function public.save_schedule_template(p_id uuid, p_service uuid, p_trainer uuid, p_weekdays integer[],
  p_time time, p_starts date, p_ends date, p_active boolean)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Schedule administration required' using errcode = '42501';
  end if;
  if p_active and not exists (
    select 1 from public.trainer_services ts join public.services s on s.id = ts.service_id
    join public.trainers t on t.id = ts.trainer_id
    where ts.trainer_id = p_trainer and ts.service_id = p_service and ts.active and t.active and s.active
      and s.kind is not null and s.max_capacity is not null
    for share of ts,s,t
  ) then raise exception 'Active trainer assignment and configured service required' using errcode = 'HF030'; end if;
  if p_id is null then
    insert into harmony_private.schedule_templates(service_id,trainer_id,weekdays,local_time,starts_on,ends_on,active)
    values(p_service,p_trainer,p_weekdays,p_time,p_starts,p_ends,p_active) returning id into v_id;
  else
    update harmony_private.schedule_templates set service_id=p_service, trainer_id=p_trainer,
      weekdays=p_weekdays, local_time=p_time, starts_on=p_starts, ends_on=p_ends, active=p_active
    where id = p_id returning id into v_id;
    if not found then raise exception 'Schedule template unavailable' using errcode = 'HF030'; end if;
  end if;
  return v_id;
end;
$$;

create function public.preview_schedule_template(p_id uuid, p_from date, p_weeks integer)
returns table (local_date date, starts_at timestamptz, status text, class_id uuid, revision text,
  kind text, capacity integer, duration_minutes integer, price_amount numeric, currency text, free_cancellation_hours integer)
language plpgsql security definer set search_path = ''
as $$
declare
  v_template harmony_private.schedule_templates;
  v_service public.services;
  v_ready boolean;
  v_cutoff integer;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Schedule administration required' using errcode = '42501';
  end if;
  if p_from is null or not isfinite(p_from) or p_weeks is null or p_weeks not in (1,2,4,8) then
    raise exception 'Invalid generation period' using errcode = '22023';
  end if;
  select * into v_template from harmony_private.schedule_templates t where t.id = p_id;
  if not found or not v_template.active then raise exception 'Schedule template unavailable' using errcode = 'HF030'; end if;
  select * into v_service from public.services s where s.id = v_template.service_id;
  v_ready := v_service.active and v_service.max_capacity is not null and v_service.kind is not null and exists (
    select 1 from public.trainer_services ts join public.trainers t on t.id = ts.trainer_id
    where ts.service_id = v_template.service_id and ts.trainer_id = v_template.trainer_id and ts.active and t.active
  );
  v_cutoff := coalesce(v_service.free_cancellation_hours,
    (select ss.free_cancellation_hours from public.studio_settings ss where ss.singleton));
  return query
  with days as (
    select p_from + g.day_offset as day
    from generate_series(0, p_weeks * 7 - 1) g(day_offset)
    where p_from + g.day_offset >= v_template.starts_on
      and (v_template.ends_on is null or p_from + g.day_offset <= v_template.ends_on)
      and extract(isodow from p_from + g.day_offset)::integer = any(v_template.weekdays)
  ), candidates as (
    select d.day, harmony_private.belgrade_class_start(d.day, v_template.local_time) as class_start from days d
  )
  select x.day, x.class_start, case
      when prior.id is not null then 'existing'
      when x.class_start is null then 'invalid_time'
      when not v_ready then 'assignment'
      when busy.id is not null then 'overlap'
      else 'ready'
    end,
    coalesce(prior.id,busy.id),
    md5(jsonb_build_array(to_jsonb(v_template),to_jsonb(v_service),v_cutoff,x.day,x.class_start)::text),
    v_service.kind,v_service.max_capacity,v_service.duration_minutes,v_service.price_amount,v_service.currency,v_cutoff
  from candidates x
  left join public.classes prior on prior.template_id=p_id and prior.template_date=x.day
  left join lateral (
    select c.id from public.classes c where c.trainer_id=v_template.trainer_id and x.class_start is not null
      and c.trainer_busy_period && tstzrange(x.class_start,x.class_start + make_interval(mins => v_service.duration_minutes),'[)')
    order by c.starts_at,c.id limit 1
  ) busy on true
  where x.day >= (statement_timestamp() at time zone 'Europe/Belgrade')::date
    and (prior.id is not null or x.class_start is null or x.class_start > statement_timestamp())
  order by x.day;
end;
$$;

create function public.generate_schedule_template(p_id uuid, p_from date, p_weeks integer, p_selection jsonb)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_template harmony_private.schedule_templates;
  v_slot record;
  v_expected integer;
  v_created integer := 0;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Schedule administration required' using errcode = '42501';
  end if;
  if jsonb_typeof(p_selection) is distinct from 'object' then
    raise exception 'Invalid generation selection' using errcode = '22023';
  end if;
  select count(*) into v_expected from jsonb_object_keys(p_selection);
  if v_expected not between 1 and 56 then raise exception 'Invalid generation selection' using errcode = '22023'; end if;
  select * into v_template from harmony_private.schedule_templates t where t.id = p_id and t.active for share;
  if not found then raise exception 'Schedule preview is stale' using errcode = 'HF031'; end if;
  perform 1 from public.trainer_services ts join public.services s on s.id=ts.service_id
    join public.trainers t on t.id=ts.trainer_id
    where ts.trainer_id=v_template.trainer_id and ts.service_id=v_template.service_id
    for share of ts,s,t;
  perform 1 from public.studio_settings where singleton for share;
  for v_slot in select * from public.preview_schedule_template(p_id,p_from,p_weeks) p
    where p_selection ? to_char(p.local_date,'YYYY-MM-DD')
  loop
    if v_slot.status <> 'ready' or v_slot.starts_at <= clock_timestamp()
       or v_slot.revision is distinct from p_selection ->> to_char(v_slot.local_date,'YYYY-MM-DD') then
      raise exception 'Schedule preview is stale' using errcode = 'HF031';
    end if;
    insert into public.classes(service_id,trainer_id,starts_at,kind,capacity,template_id,template_date)
    values(v_template.service_id,v_template.trainer_id,v_slot.starts_at,v_slot.kind,v_slot.capacity,p_id,v_slot.local_date);
    v_created := v_created + 1;
  end loop;
  if v_created <> v_expected then raise exception 'Schedule preview is stale' using errcode = 'HF031'; end if;
  return v_created;
exception when exclusion_violation or unique_violation then
  raise exception 'Schedule preview is stale' using errcode = 'HF031';
end;
$$;

-- Clients and admins cannot bypass the booking confirmation check with a direct table update.
revoke update (trainer_id,service_id,starts_at,kind,capacity) on public.classes from authenticated;

create function public.edit_studio_class(p_id uuid, p_service uuid, p_trainer uuid, p_starts timestamptz,
  p_kind text, p_capacity integer, p_acknowledgement text default null)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_class public.classes;
  v_affected jsonb;
  v_revision text;
  v_move boolean;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Schedule administration required' using errcode = '42501';
  end if;
  select * into v_class from public.classes c where c.id=p_id and c.status='scheduled' for update;
  if not found then raise exception 'Class is unavailable' using errcode = '23514'; end if;
  v_move := (v_class.starts_at,v_class.trainer_id,v_class.service_id,v_class.kind)
    is distinct from (p_starts,p_trainer,p_service,p_kind);
  if v_move then
    if v_class.starts_at <= clock_timestamp() or p_starts <= clock_timestamp()
       or exists (select 1 from public.bookings b where b.class_id=p_id and
         (b.status in ('attended','no_show') or b.pair_charge_pending)) then
      raise exception 'Cannot move started or settled class' using errcode = 'HF032';
    end if;
    perform 1 from public.trainer_services ts join public.services s on s.id=ts.service_id
      join public.trainers t on t.id=ts.trainer_id
      where ts.trainer_id=p_trainer and ts.service_id=p_service and ts.active and t.active and s.active
      for share of ts,s,t;
    if not found then raise exception 'Active trainer assignment required' using errcode = 'HF030'; end if;
    select jsonb_agg(jsonb_build_object('id',b.id,'status',b.status,'name',c.name)
      order by b.id) into v_affected
    from public.bookings b join public.clients c on c.id=b.client_id
    where b.class_id=p_id and b.status in ('pending','confirmed');
    v_revision := md5(jsonb_build_array(to_jsonb(v_class),p_service,p_trainer,p_starts,p_kind,p_capacity,v_affected)::text);
    if v_affected is not null and p_acknowledgement is distinct from v_revision then
      return jsonb_build_object('affected',v_affected,'revision',v_revision);
    end if;
  end if;
  -- Existing triggers still verify reservations, freeze, class configuration and assignments.
  update public.classes set service_id=p_service, trainer_id=p_trainer, starts_at=p_starts, kind=p_kind, capacity=p_capacity
  where id=p_id;
  return jsonb_build_object('saved',true);
end;
$$;

revoke all on function public.list_schedule_templates(), public.save_schedule_template(uuid,uuid,uuid,integer[],time,date,date,boolean),
  public.preview_schedule_template(uuid,date,integer), public.generate_schedule_template(uuid,date,integer,jsonb),
  public.edit_studio_class(uuid,uuid,uuid,timestamptz,text,integer,text) from public,anon,authenticated;
grant execute on function public.list_schedule_templates(), public.save_schedule_template(uuid,uuid,uuid,integer[],time,date,date,boolean),
  public.preview_schedule_template(uuid,date,integer), public.generate_schedule_template(uuid,date,integer,jsonb),
  public.edit_studio_class(uuid,uuid,uuid,timestamptz,text,integer,text) to authenticated;

notify pgrst, 'reload schema';
commit;
