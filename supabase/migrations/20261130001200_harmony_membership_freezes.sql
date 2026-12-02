begin;

alter table public.memberships
  add column freeze_days_used integer not null default 0,
  add constraint memberships_freeze_limit_check check (
    freeze_days_used between 0 and coalesce((plan_terms ->> 'freeze_days')::integer, 0)
  ),
  drop constraint memberships_automatic_period_check,
  add constraint memberships_automatic_period_check check (
    not auto_activation or (
      plan_id is not null and direction is not null
      and (starts_on is null) = (expires_on is null)
      and (starts_on is null or expires_on - starts_on =
        ((plan_terms ->> 'validity_days')::integer - 1) + freeze_days_used)
    )
  );

create table public.membership_freezes (
  id uuid primary key default gen_random_uuid(),
  membership_id uuid not null references public.memberships(id),
  starts_on date not null check (isfinite(starts_on)),
  ends_on date not null check (isfinite(ends_on) and ends_on >= starts_on),
  resumed_on date check (isfinite(resumed_on) and resumed_on <= ends_on),
  created_at timestamptz not null default clock_timestamp(),
  created_by uuid not null,
  ended_at timestamptz,
  ended_by uuid,
  check ((resumed_on is null and ended_at is null and ended_by is null)
      or (resumed_on is not null and ended_at is not null and ended_by is not null)),
  effective_period daterange generated always as (
    daterange(starts_on, greatest(starts_on, least(ends_on + 1, coalesce(resumed_on, ends_on + 1))), '[)')
  ) stored
);
create index membership_freezes_membership_idx on public.membership_freezes(membership_id);

alter table public.membership_freezes enable row level security;
revoke all on public.membership_freezes from public, anon, authenticated;
grant select (id, membership_id, starts_on, ends_on, resumed_on, created_at) on public.membership_freezes to authenticated;
create policy membership_freezes_read on public.membership_freezes for select to authenticated
  using (exists (select 1 from public.memberships m where m.id = membership_id));

create function harmony_private.membership_is_frozen(p_membership_id uuid, p_date date)
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.membership_freezes f
    where f.membership_id = p_membership_id and f.effective_period @> p_date);
$$;
revoke all on function harmony_private.membership_is_frozen(uuid,date) from public, anon, authenticated;


create or replace function harmony_private.validate_membership_period()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    -- Only the freeze RPC can write freeze_days_used. It checks newly
    -- uncovered reservations before it shortens the effective period.
    if new.freeze_days_used <> old.freeze_days_used then
      if new.direction is not distinct from old.direction
         and new.starts_on is not distinct from old.starts_on
         and new.expires_on = old.expires_on + (new.freeze_days_used - old.freeze_days_used) then
        return new;
      end if;
      raise exception 'Invalid membership freeze adjustment' using errcode = '23514';
    end if;
    if (new.direction, new.starts_on, new.expires_on) is not distinct from
       (old.direction, old.starts_on, old.expires_on) then
      return new;
    end if;
    if old.auto_activation and (new.starts_on, new.expires_on) is distinct from (old.starts_on, old.expires_on) then
      -- Only the nested booking settlement is allowed to set the initial dates.
      -- Its existing confirmed reservations keep their seats and can settle normally.
      if pg_trigger_depth() > 1 and old.starts_on is null and new.starts_on is not null
         and new.direction = old.direction and new.reserved_sessions = old.reserved_sessions - 1
         and new.remaining_sessions = old.remaining_sessions - 1 then
        return new;
      end if;
      raise exception 'Automatically calculated membership dates cannot be edited' using errcode = '23514';
    end if;
  end if;
  if auth.uid() is not null and (new.direction is null or
     (not new.auto_activation and (new.starts_on is null or new.expires_on is null))) then
    raise exception 'Membership requires a direction and both dates' using errcode = '23514';
  end if;
  if new.freeze_days_used > 0 and exists (
    select 1 from public.membership_freezes f
    where f.membership_id = new.id and not isempty(f.effective_period)
      and (f.starts_on < new.starts_on or f.starts_on > new.expires_on - new.freeze_days_used
        + coalesce((select sum(upper(earlier.effective_period) - lower(earlier.effective_period))::int
            from public.membership_freezes earlier
            where earlier.membership_id = new.id and earlier.starts_on < f.starts_on), 0))
  ) then
    raise exception 'Membership period no longer covers a recorded freeze' using errcode = 'HF017';
  end if;
  if exists (
    select 1 from public.bookings b
    join public.classes c on c.id = b.class_id join public.services s on s.id = c.service_id
    where b.membership_id = new.id and b.status = 'confirmed'
      and not harmony_private.membership_covers_class(new.direction, new.starts_on, new.expires_on,
        s.direction, (c.starts_at at time zone 'Europe/Belgrade')::date)
  ) then
    raise exception 'Membership period conflicts with existing reservations' using errcode = 'HF002';
  end if;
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
      and not harmony_private.membership_is_frozen(m.id, target_date)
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

create or replace function harmony_private.sync_membership_reservation()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  previous_id uuid;
  next_id uuid;
  consume boolean := false;
  activation_date date;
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
    if consume then
      new.membership_charged := true;
      -- A no-show still consumes a visit under the existing cancellation rules.
      -- Activation is tied to attendance or a charged late cancellation.
      if new.status = 'attended' or (new.status = 'cancelled' and new.late_cancellation) then
        select (c.starts_at at time zone 'Europe/Belgrade')::date into strict activation_date
        from public.classes c where c.id = new.class_id;
      end if;
    end if;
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
      update public.memberships m set reserved_sessions = m.reserved_sessions - 1,
        remaining_sessions = m.remaining_sessions - case when consume then 1 else 0 end,
        starts_on = case when activation_date is not null and m.auto_activation and m.starts_on is null
          then activation_date else m.starts_on end,
        expires_on = case when activation_date is not null and m.auto_activation and m.starts_on is null
          then activation_date + ((m.plan_terms ->> 'validity_days')::integer - 1) else m.expires_on end
      where m.id = previous_id and m.reserved_sessions > 0;
      if not found then raise exception 'Missing membership reservation' using errcode = '23514'; end if;
    end if;
    if next_id is not null then
      update public.memberships m set reserved_sessions = m.reserved_sessions + 1
      from public.classes c join public.services s on s.id = c.service_id
      where m.id = next_id and c.id = new.class_id and c.kind = 'group' and c.status = 'scheduled'
        and m.client_id = new.client_id and m.reserved_sessions < m.remaining_sessions
        and not harmony_private.membership_is_frozen(m.id, (c.starts_at at time zone 'Europe/Belgrade')::date)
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

create or replace function harmony_private.validate_class_membership_reservations()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  candidate record;
begin
  if new.starts_at = old.starts_at and new.service_id = old.service_id then return new; end if;
  for candidate in
    select m.id, m.direction, m.starts_on, m.expires_on, m.plan_terms, s.direction as service_direction
    from public.bookings b join public.memberships m on m.id = b.membership_id
    cross join public.services s
    where b.class_id = old.id and b.status = 'confirmed' and s.id = new.service_id
    order by m.id for share of m
  loop
    if harmony_private.membership_is_frozen(candidate.id, (new.starts_at at time zone 'Europe/Belgrade')::date) then
      raise exception 'Class falls inside a membership freeze' using errcode = 'HF016';
    end if;
    if not harmony_private.plan_allows_service(candidate.plan_terms, new.service_id)
       or not harmony_private.membership_covers_class(candidate.direction, candidate.starts_on, candidate.expires_on,
       candidate.service_direction, (new.starts_at at time zone 'Europe/Belgrade')::date) then
      raise exception 'Class date or service conflicts with membership reservations' using errcode = 'HF002';
    end if;
  end loop;
  return new;
end;
$$;

create or replace function harmony_private.save_studio_membership(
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
  v_auto_activation boolean := p_plan_id is not null;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Membership access denied' using errcode = '42501';
  end if;
  if p_plan_id is not null then
    if p_membership_id is not null or p_starts_on is not null or p_expires_on is not null then
      raise exception 'Catalog issuance uses automatic activation' using errcode = '23514';
    end if;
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

  if p_membership_id is not null then
    select m.auto_activation, m.starts_on, m.expires_on into strict v_auto_activation, v_saved.starts_on, v_saved.expires_on
    from public.memberships m where m.id = p_membership_id;
    if v_auto_activation then
      p_starts_on := v_saved.starts_on;
      p_expires_on := v_saved.expires_on;
    end if;
  end if;
  if not v_auto_activation and (
    p_starts_on is null or p_expires_on is null or p_starts_on > p_expires_on
    or not isfinite(p_starts_on) or not isfinite(p_expires_on)
  ) then
    raise exception 'Invalid membership period' using errcode = '23514';
  end if;

  if p_remaining > 0 then
    -- Lock all candidate classes before writing the membership. Use a stable
    -- order for the locks, then process requests independently by class date.
    v_class_ids := array(
      select c.id from public.classes c join public.services s on s.id = c.service_id
      where c.kind = 'group' and c.status = 'scheduled' and c.starts_at > clock_timestamp()
        and not harmony_private.membership_is_frozen(p_membership_id, (c.starts_at at time zone 'Europe/Belgrade')::date)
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
    insert into public.memberships (client_id, name, total_sessions, remaining_sessions, direction, starts_on, expires_on, plan_id, plan_terms, auto_activation)
    values (v_client_id, btrim(p_name), p_total, p_remaining, p_direction, p_starts_on, p_expires_on, p_plan_id, v_terms, v_auto_activation)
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
      from (select id, client_id, name, total_sessions, remaining_sessions, reserved_sessions, direction, starts_on, expires_on, plan_id, plan_terms, auto_activation,
        freeze_days_used, coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'starts_on', f.starts_on, 'ends_on', f.ends_on, 'resumed_on', f.resumed_on) order by f.starts_on, f.id)
          from public.membership_freezes f where f.membership_id = m.id), '[]'::jsonb) as freezes
        from public.memberships m where p_admin or m.client_id = v_client_id) item
    ), '[]'::jsonb),
    'assignments', coalesce((
      select jsonb_agg(to_jsonb(item) order by trainer_id, service_id)
      from (select trainer_id, service_id from public.trainer_services ts where p_admin and ts.active) item
    ), '[]'::jsonb)
  );
end;
$$;
create function public.manage_membership_freeze(
  p_membership_id uuid, p_starts_on date default null, p_ends_on date default null, p_freeze_id uuid default null
) returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
  v_today date;
  v_membership public.memberships;
  v_freeze public.membership_freezes;
  v_delta integer;
  v_id uuid;
  v_conflicts jsonb;
  v_conflict_period daterange;
begin
  if v_actor is null or not harmony_private.is_admin() then
    raise exception 'Membership freeze access denied' using errcode = '42501';
  end if;

  -- Match booking RPCs: serialize edits for the client before taking the pass lock.
  perform 1 from public.clients c
  where c.id = (select m.client_id from public.memberships m where m.id = p_membership_id)
  for no key update;
  select * into v_membership from public.memberships m where m.id = p_membership_id for update;
  if not found then raise exception 'Membership not found' using errcode = '22023'; end if;
  v_today := (clock_timestamp() at time zone 'Europe/Belgrade')::date;

  if p_freeze_id is null then
    if p_starts_on is null or p_ends_on is null or not isfinite(p_starts_on) or not isfinite(p_ends_on)
      or p_starts_on < v_today or p_ends_on < p_starts_on
      or v_membership.starts_on is null or v_membership.expires_on is null
      or v_membership.starts_on > v_today or v_membership.expires_on < v_today
      or p_starts_on > v_membership.expires_on then
      raise exception 'Invalid freeze dates or membership is not active' using errcode = 'HF013';
    end if;
    v_delta := p_ends_on - p_starts_on + 1;
    if v_delta > coalesce((v_membership.plan_terms ->> 'freeze_days')::integer, 0) - v_membership.freeze_days_used then
      raise exception 'Membership freeze limit exceeded' using errcode = 'HF014';
    end if;
    v_conflict_period := daterange(p_starts_on, p_ends_on, '[]');
    if exists (select 1 from public.membership_freezes f where f.membership_id = p_membership_id
      and f.effective_period && v_conflict_period) then
      raise exception 'Membership freeze overlaps another freeze' using errcode = 'HF015';
    end if;
  else
    select * into v_freeze from public.membership_freezes f
    where f.id = p_freeze_id and f.membership_id = p_membership_id;
    if not found or v_freeze.resumed_on is not null or v_freeze.ends_on < v_today then
      raise exception 'Membership freeze cannot be ended' using errcode = 'HF013';
    end if;
    v_delta := greatest(v_freeze.starts_on, v_today) - v_freeze.ends_on - 1;
    -- Later freezes must still start within the term provided by the base
    -- period and the retained days of earlier freezes.
    if exists (
      select 1 from public.membership_freezes later
      where later.membership_id = p_membership_id and later.id <> v_freeze.id
        and not isempty(later.effective_period) and later.starts_on > v_freeze.starts_on
        and later.starts_on > v_membership.expires_on - v_membership.freeze_days_used + v_delta
          + coalesce((select sum(upper(earlier.effective_period) - lower(earlier.effective_period))::int
              from public.membership_freezes earlier
              where earlier.membership_id = p_membership_id and earlier.starts_on < later.starts_on), 0)
    ) then
      raise exception 'Shortened term no longer covers a later freeze' using errcode = 'HF017';
    end if;
    -- Only reservations that lose coverage because of the shortened expiry.
    v_conflict_period := daterange(v_membership.expires_on + v_delta, v_membership.expires_on, '(]');
  end if;

  select jsonb_agg(jsonb_build_object('id', b.id, 'service', s.name ->> 'ru',
    'date', d.local_start::date, 'time', to_char(d.local_start, 'HH24:MI'))
    order by c.starts_at, b.id) into v_conflicts
  from public.bookings b
  join public.classes c on c.id = b.class_id
  join public.services s on s.id = c.service_id
  cross join lateral (select c.starts_at at time zone 'Europe/Belgrade' as local_start) d
  where b.membership_id = p_membership_id and b.status = 'confirmed'
    and v_conflict_period @> d.local_start::date;
  if v_conflicts is not null then
    raise exception 'Membership freeze conflicts with confirmed bookings'
      using errcode = 'HF012', detail = v_conflicts::text;
  end if;

  if p_freeze_id is null then
    insert into public.membership_freezes(membership_id, starts_on, ends_on, created_by)
    values (p_membership_id, p_starts_on, p_ends_on, v_actor) returning id into v_id;
  else
    update public.membership_freezes set resumed_on = v_today, ended_at = clock_timestamp(), ended_by = v_actor
    where id = p_freeze_id returning id into v_id;
  end if;
  update public.memberships set freeze_days_used = freeze_days_used + v_delta,
    expires_on = expires_on + v_delta where id = p_membership_id;
  return v_id;
end;
$$;

revoke all on function public.manage_membership_freeze(uuid,date,date,uuid) from public, anon, authenticated;
grant execute on function public.manage_membership_freeze(uuid,date,date,uuid) to authenticated;

notify pgrst, 'reload schema';
commit;
