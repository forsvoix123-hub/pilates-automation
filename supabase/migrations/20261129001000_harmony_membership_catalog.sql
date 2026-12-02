begin;

create table public.membership_plans (
  id uuid primary key default gen_random_uuid(),
  name text not null check (btrim(name) <> ''),
  price_rsd numeric(12,2) not null check (price_rsd >= 0 and price_rsd <> 'NaN'::numeric),
  total_sessions integer not null check (total_sessions > 0),
  validity_days integer not null check (validity_days > 0),
  freeze_days integer not null check (freeze_days >= 0),
  active boolean not null default true
);
create table public.membership_plan_services (
  plan_id uuid not null references public.membership_plans(id),
  service_id uuid not null references public.services(id),
  primary key (plan_id, service_id)
);

alter table public.membership_plans enable row level security;
alter table public.membership_plan_services enable row level security;
revoke all on public.membership_plans, public.membership_plan_services from public, anon, authenticated;
grant select on public.membership_plans, public.membership_plan_services to authenticated;
create policy membership_plans_admin_read on public.membership_plans for select to authenticated
  using ((select harmony_private.is_admin()));
create policy membership_plan_services_admin_read on public.membership_plan_services for select to authenticated
  using ((select harmony_private.is_admin()));

alter table public.memberships
  add column plan_id uuid references public.membership_plans(id),
  add column plan_terms jsonb,
  add constraint memberships_plan_snapshot_check check (
    (plan_id is null and plan_terms is null)
    or (plan_id is not null and plan_terms is not null and jsonb_typeof(plan_terms) = 'object')
  );

create function harmony_private.lock_membership_plan_terms()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if (new.plan_id, new.plan_terms) is distinct from (old.plan_id, old.plan_terms) then
    raise exception 'Issued membership terms are immutable' using errcode = '23514';
  end if;
  return new;
end;
$$;
revoke all on function harmony_private.lock_membership_plan_terms() from public, anon, authenticated;
create trigger memberships_lock_plan_terms before update of plan_id, plan_terms on public.memberships
for each row execute function harmony_private.lock_membership_plan_terms();

-- Legacy memberships still use the existing direction/date checks.
create function harmony_private.plan_allows_service(p_terms jsonb, p_service_id uuid)
returns boolean language sql immutable set search_path = ''
as $$
  select p_terms is null or coalesce((p_terms -> 'service_ids') ? p_service_id::text, false);
$$;
revoke all on function harmony_private.plan_allows_service(jsonb,uuid) from public, anon, authenticated;

create function public.save_membership_plan(
  p_name text, p_price_rsd numeric, p_total_sessions integer, p_validity_days integer,
  p_freeze_days integer, p_active boolean, p_service_ids uuid[], p_id uuid default null
) returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Membership plan access denied' using errcode = '42501';
  end if;
  if p_service_ids is null or exists (
    select 1 from unnest(p_service_ids) mapped(id)
    where not exists (select 1 from public.services s where s.id = mapped.id)
  ) then
    raise exception 'Invalid membership plan services' using errcode = '23514';
  end if;
  if p_id is null then
    insert into public.membership_plans (name, price_rsd, total_sessions, validity_days, freeze_days, active)
    values (btrim(p_name), p_price_rsd, p_total_sessions, p_validity_days, p_freeze_days, p_active)
    returning id into v_id;
  else
    update public.membership_plans set name = btrim(p_name), price_rsd = p_price_rsd,
      total_sessions = p_total_sessions, validity_days = p_validity_days, freeze_days = p_freeze_days, active = p_active
    where id = p_id returning id into v_id;
    if not found then raise exception 'Membership plan is unavailable' using errcode = 'HF010'; end if;
    delete from public.membership_plan_services
    where plan_id = v_id and not (service_id = any(p_service_ids));
  end if;
  insert into public.membership_plan_services (plan_id, service_id)
    select distinct v_id, mapped.id from unnest(p_service_ids) mapped(id)
    on conflict (plan_id, service_id) do nothing;
  return v_id;
end;
$$;
revoke all on function public.save_membership_plan(text,numeric,integer,integer,integer,boolean,uuid[],uuid)
  from public, anon, authenticated;
grant execute on function public.save_membership_plan(text,numeric,integer,integer,integer,boolean,uuid[],uuid)
  to authenticated;

create or replace function harmony_private.sync_membership_reservation()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  previous_id uuid;
  next_id uuid;
  consume boolean := false;
begin
  if tg_op = 'UPDATE' then
    if old.membership_id is not null and new.membership_id is distinct from old.membership_id then
      raise exception 'Membership assignment is immutable after reservation' using errcode = '23514';
    end if;
    if old.status in ('attended', 'no_show') and
       (new.status <> old.status or new.membership_id is distinct from old.membership_id) then
      raise exception 'Final attendance cannot be reassigned or reversed' using errcode = '23514';
    end if;
    if old.refunded_at is not null and (new.refunded_at,new.refund_source,new.refund_reason)
      is distinct from (old.refunded_at,old.refund_source,old.refund_reason) then
      raise exception 'Refund is already recorded' using errcode = 'HF007';
    end if;
    new.membership_charged := old.membership_charged;
    consume := old.status = 'confirmed' and old.membership_id is not null and (
      new.status in ('attended','no_show') or (new.status = 'cancelled' and new.late_cancellation)
    );
    if new.status in ('attended','no_show') and old.status <> new.status and new.membership_id is not null and not consume then
      raise exception 'Attendance requires a confirmed membership booking' using errcode = '23514';
    end if;
    if consume then new.membership_charged := true; end if;
    if old.refunded_at is null and new.refunded_at is not null then
      if not old.membership_charged then raise exception 'No membership charge to refund' using errcode = 'HF007'; end if;
      update public.memberships set remaining_sessions = remaining_sessions + 1
      where id = old.membership_id and remaining_sessions < total_sessions;
      if not found then raise exception 'Refund exceeds membership total' using errcode = 'HF008'; end if;
    end if;
  elsif tg_op = 'INSERT' then
    if new.membership_id is not null and new.status <> 'confirmed' then
      raise exception 'Confirm a membership booking before settling it' using errcode = '23514';
    end if;
    if new.membership_charged or new.refunded_at is not null then
      raise exception 'Membership charges require a booking transition' using errcode = '23514';
    end if;
  end if;

  if tg_op <> 'INSERT' and old.status = 'confirmed' then previous_id := old.membership_id; end if;
  if tg_op <> 'DELETE' and new.status = 'confirmed' then next_id := new.membership_id; end if;
  if previous_id is distinct from next_id then
    if previous_id is not null then
      update public.memberships set reserved_sessions = reserved_sessions - 1,
        remaining_sessions = remaining_sessions - case when consume then 1 else 0 end
      where id = previous_id and reserved_sessions > 0;
      if not found then raise exception 'Missing membership reservation' using errcode = '23514'; end if;
    end if;
    if next_id is not null then
      update public.memberships m set reserved_sessions = m.reserved_sessions + 1
      from public.classes c join public.services s on s.id = c.service_id
      where m.id = next_id and c.id = new.class_id and c.kind = 'group' and c.status = 'scheduled'
        and m.client_id = new.client_id and m.reserved_sessions < m.remaining_sessions
        and harmony_private.plan_allows_service(m.plan_terms, c.service_id)
      and harmony_private.membership_covers_class(m.direction,m.starts_on,m.expires_on,
          s.direction,(c.starts_at at time zone 'Europe/Belgrade')::date);
      if not found then raise exception 'No available membership sessions' using errcode = 'HF001'; end if;
    end if;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

create or replace function harmony_private.group_membership(p_client_id uuid, p_class_id uuid, p_fail_if_exhausted boolean default true)
returns uuid language plpgsql set search_path = ''
as $$
declare
  target_direction text;
  target_service uuid;
  target_date date;
  selected uuid;
  has_matching boolean := false;
  candidate record;
begin
  select c.service_id, s.direction, (c.starts_at at time zone 'Europe/Belgrade')::date
    into target_service, target_direction, target_date
  from public.classes c join public.services s on s.id = c.service_id
  where c.id = p_class_id and c.kind = 'group';
  if not found then return null; end if;

  for candidate in
    select m.id, m.reserved_sessions, m.remaining_sessions
    from public.memberships m
    where m.client_id = p_client_id
      and harmony_private.plan_allows_service(m.plan_terms, target_service)
      and harmony_private.membership_covers_class(m.direction, m.starts_on, m.expires_on, target_direction, target_date)
    order by m.expires_on nulls last, m.id
    for update
  loop
    has_matching := true;
    if candidate.reserved_sessions < candidate.remaining_sessions then
      selected := candidate.id;
      exit;
    end if;
  end loop;
  if selected is null and has_matching and p_fail_if_exhausted then
    raise exception 'No available membership sessions' using errcode = 'HF001';
  end if;
  return selected;
end;
$$;

create or replace function harmony_private.validate_class_membership_reservations()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  candidate record;
begin
  if new.starts_at = old.starts_at and new.service_id = old.service_id then return new; end if;
  for candidate in
    select m.direction, m.starts_on, m.expires_on, m.plan_terms, s.direction as service_direction
    from public.bookings b join public.memberships m on m.id = b.membership_id
    cross join public.services s
    where b.class_id = old.id and b.status = 'confirmed' and s.id = new.service_id
    order by m.id for share of m
  loop
    if not harmony_private.plan_allows_service(candidate.plan_terms, new.service_id)
       or not harmony_private.membership_covers_class(candidate.direction, candidate.starts_on, candidate.expires_on,
       candidate.service_direction, (new.starts_at at time zone 'Europe/Belgrade')::date) then
      raise exception 'Class date or service conflicts with membership reservations' using errcode = 'HF002';
    end if;
  end loop;
  return new;
end;
$$;

create function harmony_private.save_studio_membership(
  p_direction text, p_starts_on date, p_expires_on date, p_remaining integer,
  p_membership_id uuid, p_client_id uuid, p_name text, p_total integer, p_plan_id uuid
) returns public.memberships
language plpgsql security definer set search_path = ''
as $$
declare
  v_client_id uuid;
  v_class_ids uuid[];
  v_saved public.memberships;
  v_available integer;
  v_request record;
  v_terms jsonb;
  v_plan public.membership_plans;
  v_service_ids uuid[];
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Membership access denied' using errcode = '42501';
  end if;
  if p_plan_id is not null then
    select * into v_plan from public.membership_plans where id = p_plan_id and active for share;
    if not found then raise exception 'Membership plan is unavailable' using errcode = 'HF010'; end if;
    select array_agg(service_id order by service_id) into v_service_ids
    from public.membership_plan_services where plan_id = p_plan_id;
    if v_service_ids is null then raise exception 'Membership plan has no mapped services' using errcode = 'HF011'; end if;
    if not exists (select 1 from public.services s where s.id = any(v_service_ids) and s.direction = p_direction) then
      raise exception 'Membership plan has no mapped services for this direction' using errcode = 'HF011';
    end if;
    v_terms := jsonb_build_object('name', v_plan.name, 'price_rsd', v_plan.price_rsd,
      'total_sessions', v_plan.total_sessions, 'validity_days', v_plan.validity_days,
      'freeze_days', v_plan.freeze_days, 'service_ids', v_service_ids);
    p_name := v_plan.name;
    p_total := v_plan.total_sessions;
    p_remaining := p_total;
  end if;
  if p_direction is null or p_direction not in ('pilates', 'beauty')
     or p_starts_on is null or p_expires_on is null or p_starts_on > p_expires_on
     or not isfinite(p_starts_on) or not isfinite(p_expires_on)
     or p_remaining is null or p_remaining < 0 then
    raise exception 'Invalid membership period or balance' using errcode = '23514';
  end if;

  if p_membership_id is null then
    v_client_id := p_client_id;
    if p_name is null or btrim(p_name) = '' or p_total is null or p_total < 1 or p_remaining > p_total then
      raise exception 'Invalid membership name or total' using errcode = '23514';
    end if;
  else
    select m.client_id, m.plan_terms into v_client_id, v_terms from public.memberships m where m.id = p_membership_id;
  end if;

  -- Booking RPCs use the same client lock before they lock a class. Class
  -- cancellation does not need the client lock and takes the class first.
  perform 1 from public.clients where id = v_client_id for no key update;
  if not found then
    raise exception 'Client or membership not found' using errcode = '22023';
  end if;

  if p_remaining > 0 then
    -- Lock all candidate classes before writing the membership. Use a stable
    -- order for the locks, then process requests independently by class date.
    v_class_ids := array(
      select c.id from public.classes c join public.services s on s.id = c.service_id
      where c.kind = 'group' and c.status = 'scheduled' and c.starts_at > clock_timestamp()
        and harmony_private.plan_allows_service(v_terms, c.service_id)
        and harmony_private.membership_covers_class(p_direction, p_starts_on, p_expires_on,
          s.direction, (c.starts_at at time zone 'Europe/Belgrade')::date)
        and exists (
          select 1 from public.bookings b
          where b.class_id = c.id and b.client_id = v_client_id and b.status = 'pending'
        )
      order by c.id
      for update of c
    );
  end if;

  if p_membership_id is null then
    insert into public.memberships (client_id, name, total_sessions, remaining_sessions, direction, starts_on, expires_on, plan_id, plan_terms)
    values (v_client_id, btrim(p_name), p_total, p_remaining, p_direction, p_starts_on, p_expires_on, p_plan_id, v_terms)
    returning * into v_saved;
  else
    update public.memberships m
    set remaining_sessions = p_remaining, direction = p_direction, starts_on = p_starts_on, expires_on = p_expires_on
    where m.id = p_membership_id and m.client_id = v_client_id
    returning * into v_saved;
    if not found then
      raise exception 'Membership not found' using errcode = '22023';
    end if;
  end if;

  v_available := v_saved.remaining_sessions - v_saved.reserved_sessions;
  if cardinality(v_class_ids) > 0 and v_available > 0 then
    for v_request in
      select b.id from public.bookings b join public.classes c on c.id = b.class_id
      where b.client_id = v_client_id and b.status = 'pending'
        and c.id = any(v_class_ids) and c.starts_at > clock_timestamp()
      order by c.starts_at, b.created_at, b.id
    loop
      exit when v_available = 0;
      -- The same booking keeps its seat. The existing trigger reserves one
      -- session on this membership as it moves from pending to confirmed.
      update public.bookings set status = 'confirmed', membership_id = v_saved.id
      where id = v_request.id and status = 'pending';
      if found then v_available := v_available - 1; end if;
    end loop;
    select * into v_saved from public.memberships where id = v_saved.id;
  end if;
  return v_saved;
end;
$$;

revoke all on function harmony_private.save_studio_membership(text,date,date,integer,uuid,uuid,text,integer,uuid)
  from public, anon, authenticated;

create or replace function public.save_studio_membership(
  p_direction text, p_starts_on date, p_expires_on date, p_remaining integer,
  p_membership_id uuid default null, p_client_id uuid default null,
  p_name text default null, p_total integer default null
) returns public.memberships
language sql security definer set search_path = ''
as $$
  select * from harmony_private.save_studio_membership(p_direction, p_starts_on, p_expires_on, p_remaining,
    p_membership_id, p_client_id, p_name, p_total, null);
$$;

create function public.issue_studio_membership_from_plan(
  p_plan_id uuid, p_client_id uuid, p_direction text, p_starts_on date, p_expires_on date
) returns public.memberships
language sql security definer set search_path = ''
as $$
  select * from harmony_private.save_studio_membership(p_direction, p_starts_on, p_expires_on, null,
    null, p_client_id, null, null, p_plan_id);
$$;
revoke all on function public.issue_studio_membership_from_plan(uuid,uuid,text,date,date) from public, anon, authenticated;
grant execute on function public.issue_studio_membership_from_plan(uuid,uuid,text,date,date) to authenticated;

create or replace function public.load_studio_snapshot(p_admin boolean default false)
returns jsonb language plpgsql stable security invoker set search_path = ''
as $$
declare
  v_client_id uuid;
begin
  if auth.uid() is null or (p_admin and not harmony_private.is_admin()) then
    raise exception 'Studio access denied' using errcode = '42501';
  end if;
  if not p_admin then
    select c.id into v_client_id from public.clients c where c.auth_user_id = auth.uid();
  end if;

  return jsonb_build_object(
    'client_id', v_client_id,
    'today', (now() at time zone 'Europe/Belgrade')::date,
    'free_cancellation_hours', (select free_cancellation_hours from public.studio_settings where singleton),
    'clients', coalesce((
      select jsonb_agg(to_jsonb(item) order by name, id)
      from (select id, name, email from public.clients c where p_admin or c.id = v_client_id) item
    ), '[]'::jsonb),
    'trainers', coalesce((
      select jsonb_agg(to_jsonb(item) order by name, id)
      from (select id, name, direction, active from public.trainers t where true) item
    ), '[]'::jsonb),
    'services', coalesce((
      select jsonb_agg(to_jsonb(item) order by id)
      from (select id, direction, name, description, duration_minutes, price_amount, currency, active from public.services s where true) item
    ), '[]'::jsonb),
    'classes', coalesce((
      select jsonb_agg(to_jsonb(item) order by starts_at, id)
      from (select id, trainer_id, service_id, starts_at, kind, capacity, occupied_seats, status from public.classes c where true) item
    ), '[]'::jsonb),
    'bookings', coalesce((
      select jsonb_agg(to_jsonb(item) order by created_at desc, id desc)
      from (select id, client_id, class_id, status, cancellation_source, membership_id, late_cancellation, membership_charged, refunded_at,
                   refund_source, case when p_admin then refund_reason end as refund_reason, created_at from public.bookings b where p_admin or b.client_id = v_client_id) item
    ), '[]'::jsonb),
    'membership_plans', case when p_admin then coalesce((
      select jsonb_agg(to_jsonb(item) order by name, id)
      from (
        select p.*, array(select ps.service_id from public.membership_plan_services ps
          where ps.plan_id = p.id order by ps.service_id) as service_ids
        from public.membership_plans p
      ) item
    ), '[]'::jsonb) else '[]'::jsonb end,
    'memberships', coalesce((
      select jsonb_agg(to_jsonb(item) order by id)
      from (select id, client_id, name, total_sessions, remaining_sessions, reserved_sessions, direction, starts_on, expires_on, plan_id, plan_terms from public.memberships m where p_admin or m.client_id = v_client_id) item
    ), '[]'::jsonb),
    'assignments', coalesce((
      select jsonb_agg(to_jsonb(item) order by trainer_id, service_id)
      from (select trainer_id, service_id from public.trainer_services ts where p_admin and ts.active) item
    ), '[]'::jsonb)
  );
end;
$$;

notify pgrst, 'reload schema';
commit;
