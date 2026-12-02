begin;

-- Unclassified legacy services may have existing classes of several formats.
alter table public.services
  add column kind text check (kind in ('group','individual','pair','procedure')),
  add column max_capacity integer check (max_capacity > 0),
  add column booking_policy text check (booking_policy in ('membership_auto','manual')),
  add column free_cancellation_hours integer check (free_cancellation_hours >= 0),
  add column schedule_color text check (schedule_color ~ '^#[0-9a-fA-F]{6}$'),
  add constraint services_kind_configuration_check check (
    kind is null or (max_capacity is not null and booking_policy is not null and free_cancellation_hours is not null
      and coalesce(btrim(name ->> 'ru'), '') <> '' and coalesce(btrim(name ->> 'en'), '') <> ''
      and coalesce(btrim(name ->> 'sr'), '') <> ''
      and (kind = 'group' or booking_policy = 'manual')
      and (kind <> 'individual' or max_capacity = 1) and (kind <> 'pair' or max_capacity = 2))
  );

alter table public.classes
  drop constraint classes_kind_check,
  add constraint classes_kind_check check (kind in ('group','individual','pair','procedure')),
  add column max_capacity integer,
  add column duration_minutes integer,
  add column free_cancellation_hours integer,
  add column booking_policy text,
  add column price_amount numeric(12,2),
  add column currency text,
  add column schedule_color text;

update public.classes c set duration_minutes = s.duration_minutes, price_amount = s.price_amount,
  currency = s.currency, free_cancellation_hours = settings.free_cancellation_hours,
  booking_policy = case when c.kind = 'group' then 'membership_auto' else 'manual' end
from public.services s cross join public.studio_settings settings where s.id = c.service_id and settings.singleton;

alter table public.classes
  alter column duration_minutes set not null,
  alter column free_cancellation_hours set not null,
  alter column booking_policy set not null,
  alter column price_amount set not null,
  alter column currency set not null,
  add constraint classes_service_snapshot_check check (
    duration_minutes > 0 and free_cancellation_hours >= 0 and price_amount >= 0 and price_amount <> 'NaN'::numeric
      and currency ~ '^[A-Z]{3}$' and booking_policy in ('membership_auto','manual')
      and (kind = 'group' or booking_policy = 'manual')
      and (kind <> 'pair' or capacity = 2)
      and (max_capacity is null or capacity <= max_capacity)
      and (schedule_color is null or schedule_color ~ '^#[0-9a-fA-F]{6}$')
  );

create function harmony_private.snapshot_class_service()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_service public.services;
begin
  if tg_op = 'UPDATE' then
    if (new.service_id, new.kind) is not distinct from (old.service_id, old.kind) then
      if (new.duration_minutes,new.free_cancellation_hours,new.booking_policy,new.price_amount,new.currency,new.schedule_color,new.max_capacity)
         is distinct from (old.duration_minutes,old.free_cancellation_hours,old.booking_policy,old.price_amount,old.currency,old.schedule_color,old.max_capacity) then
        raise exception 'Class service terms cannot be edited directly' using errcode = '23514';
      end if;
      return new;
    end if;
    if exists (select 1 from public.bookings b where b.class_id = old.id) then
      raise exception 'Cannot change service or format with booking history' using errcode = 'HF020';
    end if;
  end if;
  select * into strict v_service from public.services s where s.id = new.service_id and s.active for share;
  if v_service.kind is not null and v_service.kind <> new.kind then
    raise exception 'Class format must match the configured service' using errcode = '23514';
  end if;
  new.max_capacity := v_service.max_capacity;
  new.duration_minutes := v_service.duration_minutes;
  new.free_cancellation_hours := coalesce(v_service.free_cancellation_hours,
    (select free_cancellation_hours from public.studio_settings where singleton));
  new.booking_policy := case when new.kind = 'group' then coalesce(v_service.booking_policy, 'membership_auto')
    else 'manual' end;
  new.price_amount := v_service.price_amount;
  new.currency := v_service.currency;
  new.schedule_color := v_service.schedule_color;
  return new;
end;
$$;
revoke all on function harmony_private.snapshot_class_service() from public, anon, authenticated;
create trigger classes_snapshot_service before insert or update on public.classes
for each row execute function harmony_private.snapshot_class_service();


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
  where c.id = p_class_id and c.booking_policy = 'membership_auto';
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
      where m.id = next_id and c.id = new.class_id and c.status = 'scheduled'
        and m.client_id = new.client_id and m.reserved_sessions < m.remaining_sessions
        and not harmony_private.membership_is_frozen(m.id, (c.starts_at at time zone 'Europe/Belgrade')::date)
        and (c.kind = 'group' or m.plan_terms is not null)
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
      where c.booking_policy = 'membership_auto' and c.status = 'scheduled' and c.starts_at > clock_timestamp()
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

create or replace function public.create_booking(p_class_id uuid, p_client_id uuid default null)
returns public.bookings language plpgsql security definer set search_path = ''
as $$
declare
  v_admin boolean := harmony_private.is_admin();
  v_client_id uuid;
  v_class public.classes;
  v_booking public.bookings;
  v_membership_id uuid;
begin
  if auth.uid() is null or (p_client_id is not null and not v_admin) then
    raise exception 'Booking access denied' using errcode = '42501';
  end if;
  if v_admin and p_client_id is not null then
    v_client_id := p_client_id;
  else
    select id into v_client_id from public.clients where auth_user_id = auth.uid();
  end if;
  if v_client_id is null then
    raise exception 'Client profile required' using errcode = '42501';
  end if;

  -- Serialize requests with membership changes before taking any class lock.
  perform 1 from public.clients where id = v_client_id and (v_admin or auth_user_id = auth.uid())
    for no key update;
  if not found then
    raise exception 'Client profile required' using errcode = '42501';
  end if;

  select * into v_class from public.classes where id = p_class_id for update;
  if not found or v_class.status <> 'scheduled' then
    raise exception 'Class is unavailable' using errcode = '23514';
  end if;
  -- Serialize against deactivation, without changing existing bookings.
  perform 1 from public.services s where s.id = v_class.service_id and s.active for share;
  if not found then raise exception 'Service is disabled' using errcode = 'HF018'; end if;
  if v_class.starts_at <= clock_timestamp() then
    raise exception 'Class has already started' using errcode = 'HF003';
  end if;
  if exists (select 1 from public.bookings where client_id = v_client_id and class_id = p_class_id
             and status in ('pending', 'confirmed', 'attended', 'no_show')) then
    raise exception 'Client already has an active booking' using errcode = '23505';
  end if;
  if v_class.occupied_seats >= v_class.capacity then
    raise exception 'Class is full' using errcode = '23514';
  end if;

  -- Evaluate the client's current eligibility on every attempt.
  v_membership_id := harmony_private.group_membership(v_client_id, p_class_id);
  insert into public.bookings (client_id, class_id, status, membership_id)
    values (v_client_id, p_class_id, case when v_membership_id is null then 'pending' else 'confirmed' end,
            v_membership_id) returning * into v_booking;
  return v_booking;
end;
$$;

create or replace function public.change_booking(p_booking_id uuid, p_action text, p_membership_id uuid)
returns public.bookings language plpgsql security definer set search_path = ''
as $$
declare
  v_admin boolean := harmony_private.is_admin();
  v_booking public.bookings;
  v_status text;
  v_membership_id uuid;
  v_class public.classes;
  v_start timestamptz;
  v_end timestamptz;
  v_decision_time timestamptz;
  v_free_hours integer;
  v_late boolean := false;
begin
  if auth.uid() is null or (p_membership_id is not null and (not v_admin or p_action is distinct from 'approve')) then
    raise exception 'Booking access denied' using errcode = '42501';
  end if;
  select b.* into v_booking
    from public.bookings b join public.clients c on c.id = b.client_id
    where b.id = p_booking_id and (v_admin or c.auth_user_id = auth.uid());
  if not found then
    raise exception 'Booking access denied' using errcode = '42501';
  end if;
  perform 1 from public.clients where id = v_booking.client_id and (v_admin or auth_user_id = auth.uid())
    for no key update;
  if not found then
    raise exception 'Booking access denied' using errcode = '42501';
  end if;
  -- After the client lock, keep the class-before-booking lock order.
  select c.* into v_class from public.classes c
  where c.id = v_booking.class_id and c.status = 'scheduled' for update;
  if not found then
    raise exception 'Class is unavailable' using errcode = '23514';
  end if;
  select b.* into v_booking
    from public.bookings b join public.clients c on c.id = b.client_id
    where b.id = p_booking_id and (v_admin or c.auth_user_id = auth.uid())
    for update of b;
  if not found then
    raise exception 'Booking access denied' using errcode = '42501';
  end if;
  v_start := v_class.starts_at;
  v_end := v_start + make_interval(mins => v_class.duration_minutes);
  v_free_hours := v_class.free_cancellation_hours;
  v_status := case
    when p_action = 'cancel' and v_booking.status in ('pending', 'confirmed') then 'cancelled'
    when v_admin and p_action = 'reject' and v_booking.status = 'pending' then 'rejected'
    when v_admin and p_action = 'approve' and v_booking.status = 'pending' then 'confirmed'
    when v_admin and p_action = 'no-show' and v_booking.status = 'confirmed' then 'no_show'
    when v_admin and p_action = 'attend' and v_booking.status = 'confirmed' then 'attended'
  end;
  if v_status is null then
    raise exception 'Booking transition denied' using errcode = '42501';
  end if;
  v_decision_time := clock_timestamp();
  if p_action = 'approve' and v_decision_time >= v_end then
    raise exception 'Class has ended' using errcode = 'HF004';
  elsif p_action = 'attend' and v_decision_time < v_start then
    raise exception 'Class has not started' using errcode = 'HF005';
  elsif p_action = 'no-show' and v_decision_time < v_end then
    raise exception 'Class has not ended' using errcode = 'HF006';
  end if;
  if p_action = 'cancel' and v_booking.status = 'confirmed' then
    v_late := v_decision_time > v_start - make_interval(hours => v_free_hours);
  end if;
  v_membership_id := v_booking.membership_id;
  if p_action = 'approve' then
    if p_membership_id is not null then
      if v_class.booking_policy <> 'manual' then
        raise exception 'Explicit membership is only for manual services' using errcode = 'HF019';
      end if;
      -- The reservation trigger validates ownership, service, period, freeze and balance.
      v_membership_id := p_membership_id;
    else
      v_membership_id := harmony_private.group_membership(v_booking.client_id, v_booking.class_id);
    end if;
  end if;
  update public.bookings set status = v_status, membership_id = v_membership_id, late_cancellation = v_late,
    cancellation_source = case when v_status = 'cancelled' then
      case when v_admin then 'admin' else 'client' end
    end
    where id = p_booking_id returning * into v_booking;
  return v_booking;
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
      from (select id, direction, name, description, duration_minutes, price_amount, currency, active, kind, max_capacity, booking_policy, free_cancellation_hours, schedule_color from public.services s where true) item
    ), '[]'::jsonb),
    'classes', coalesce((
      select jsonb_agg(to_jsonb(item) order by starts_at, id)
      from (select id, trainer_id, service_id, starts_at, kind, capacity, occupied_seats, status, duration_minutes, free_cancellation_hours, booking_policy, price_amount, currency, schedule_color, max_capacity from public.classes c where true) item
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

create or replace function public.change_booking(p_booking_id uuid, p_action text)
returns public.bookings language sql security definer set search_path = ''
as $$
  select * from public.change_booking(p_booking_id, p_action, null::uuid);
$$;
revoke all on function public.change_booking(uuid,text,uuid) from public, anon, authenticated;
grant execute on function public.change_booking(uuid,text,uuid) to authenticated;

notify pgrst, 'reload schema';
commit;
