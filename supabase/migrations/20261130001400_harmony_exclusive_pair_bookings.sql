begin;

alter table public.services add column admin_only boolean not null default false;
-- Preserve existing IDs and history. These aliases match only complete names.
update public.services s set active = false
where exists (select 1 from jsonb_each_text(s.name) n
  where lower(btrim(n.value)) in ('body roll', 'bodyroll', 'bodi rol', U&'\0431\043E\0434\0438 \0440\043E\043B\043B'));
update public.services s set admin_only = true
where exists (select 1 from jsonb_each_text(s.name) n
  where lower(btrim(n.value)) in ('pressotherapy', 'presotherapy', 'presoterapija', 'pressoterapija',
    U&'\043F\0440\0435\0441\0441\043E\0442\0435\0440\0430\043F\0438\044F'));

create function harmony_private.enforce_special_service_access()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if new.active and exists (select 1 from jsonb_each_text(new.name) n
    where lower(btrim(n.value)) in ('body roll', 'bodyroll', 'bodi rol', U&'\0431\043E\0434\0438 \0440\043E\043B\043B')) then
    raise exception 'Body Roll is no longer offered' using errcode = 'HF025';
  end if;
  if exists (select 1 from jsonb_each_text(new.name) n
    where lower(btrim(n.value)) in ('pressotherapy', 'presotherapy', 'presoterapija', 'pressoterapija',
      U&'\043F\0440\0435\0441\0441\043E\0442\0435\0440\0430\043F\0438\044F')) then
    new.admin_only := true;
  end if;
  return new;
end;
$$;
revoke all on function harmony_private.enforce_special_service_access() from public, anon, authenticated;
create trigger services_enforce_special_access before insert or update of name, active, admin_only on public.services
for each row execute function harmony_private.enforce_special_service_access();

-- Existing amounts were specified per participant. Never reinterpret them
-- as the price for two or change them in place.
alter table public.classes add column legacy_pair_price boolean not null default false;
update public.classes set legacy_pair_price = true where kind = 'pair';

-- Old reservations retain their original seat accounting. Every new pair
-- booking consumes two seats, so it cannot coexist with even one old booking.
alter table public.bookings
  add column seat_units integer not null default 1 check (seat_units in (1, 2)),
  add column guest_note text check (length(guest_note) <= 250),
  add column pair_charge_pending boolean not null default false,
  add column pair_charge_on date,
  add column pair_settlement text check (pair_settlement in ('charge','waive')),
  add column pair_approved_by uuid,
  add column pair_approved_at timestamptz,
  add column pair_outcome_by uuid,
  add column pair_outcome_at timestamptz,
  add column pair_settled_by uuid,
  add column pair_settled_at timestamptz,
  add column refunded_by uuid,
  add constraint bookings_pair_pending_check check (
    not pair_charge_pending or (membership_id is not null and not membership_charged and pair_charge_on is not null
      and pair_settlement is null and (status in ('attended','no_show') or late_cancellation))
  ),
  add constraint bookings_pair_settlement_consistency check (
    (pair_settlement is null and pair_settled_by is null and pair_settled_at is null)
    or (pair_settlement is not null and pair_settled_by is not null and pair_settled_at is not null
      and not pair_charge_pending and membership_charged = (pair_settlement = 'charge') and pair_charge_on is not null)
  );
create unique index bookings_exclusive_pair on public.bookings(class_id)
where seat_units = 2 and status in ('pending','confirmed','attended','no_show');

create function harmony_private.pair_booking_has_conflict(p_class_id uuid, p_booking_id uuid)
returns boolean language sql stable set search_path = ''
as $$
  select exists (select 1 from public.bookings b where b.class_id = p_class_id and b.id <> p_booking_id
    and (b.status in ('pending','confirmed','attended','no_show') or b.pair_charge_pending)
    -- New pair bookings may follow a late cancellation; only legacy
    -- independent bookings are ambiguous.
    and b.seat_units = 1);
$$;
revoke all on function harmony_private.pair_booking_has_conflict(uuid,uuid) from public, anon, authenticated;

create or replace function harmony_private.sync_booking_seats()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_delta integer := 0;
  v_class_id uuid;
begin
  if tg_op <> 'INSERT' then
    v_class_id := old.class_id;
    if old.status in ('pending', 'confirmed', 'attended', 'no_show') then v_delta := -old.seat_units; end if;
  end if;
  if tg_op <> 'DELETE' then
    v_class_id := new.class_id;
    if new.status in ('pending', 'confirmed', 'attended', 'no_show') then v_delta := v_delta + new.seat_units; end if;
  end if;
  if tg_op = 'UPDATE' then
    if new.class_id <> old.class_id or new.client_id <> old.client_id or new.seat_units <> old.seat_units then
      raise exception 'Booking client and class are immutable' using errcode = '23514';
    end if;
    if old.status in ('cancelled', 'rejected') and new.status in ('pending', 'confirmed', 'attended', 'no_show') then
      raise exception 'Create a new booking instead of restoring a cancelled booking' using errcode = '23514';
    end if;
  end if;
  if v_delta <> 0 then
    update public.classes
    set occupied_seats = occupied_seats + v_delta
    where id = v_class_id
      and (v_delta < 0 or (status = 'scheduled' and occupied_seats + v_delta <= capacity));
    if not found then
      raise exception 'Class is unavailable or full' using errcode = '23514';
    end if;
  end if;
  return null;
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
  class_kind text;
  class_day date;
  transition_charge boolean;
begin
  if tg_op <> 'DELETE' then
    select c.kind, (c.starts_at at time zone 'Europe/Belgrade')::date into strict class_kind, class_day
    from public.classes c where c.id = new.class_id;
  end if;
  if tg_op = 'UPDATE' then
    if old.membership_id is not null and new.membership_id is distinct from old.membership_id then
      raise exception 'Membership assignment is immutable after reservation' using errcode = '23514';
    end if;
    if old.status in ('attended', 'no_show') and
       (new.status <> old.status or new.membership_id is distinct from old.membership_id) then
      raise exception 'Final attendance cannot be reassigned or reversed' using errcode = '23514';
    end if;
    if old.refunded_at is not null and (new.refunded_at,new.refund_source,new.refund_reason,new.refunded_by)
      is distinct from (old.refunded_at,old.refund_source,old.refund_reason,old.refunded_by) then
      raise exception 'Refund is already recorded' using errcode = 'HF007';
    end if;
    new.membership_charged := old.membership_charged;
    transition_charge := old.status = 'confirmed' and old.membership_id is not null and (
      new.status in ('attended','no_show') or (new.status = 'cancelled' and new.late_cancellation)
    );
    if new.status in ('attended','no_show') and old.status <> new.status and new.membership_id is not null and not transition_charge then
      raise exception 'Attendance requires a confirmed membership booking' using errcode = '23514';
    end if;
    new.pair_charge_pending := old.pair_charge_pending;
    new.pair_charge_on := old.pair_charge_on;
    if (new.pair_settlement, new.pair_settled_by, new.pair_settled_at) is distinct from
       (old.pair_settlement, old.pair_settled_by, old.pair_settled_at) then
      if class_kind <> 'pair' or not old.pair_charge_pending or old.pair_settlement is not null
         or new.pair_settlement is null or new.pair_settled_by is distinct from auth.uid()
         or new.pair_settled_at is null or not harmony_private.is_admin()
         or new.status <> old.status then
        raise exception 'Pair settlement is invalid or already recorded' using errcode = 'HF023';
      end if;
      new.pair_charge_pending := false;
      consume := new.pair_settlement = 'charge';
      if consume then activation_date := old.pair_charge_on; end if;
    elsif transition_charge and class_kind = 'pair' then
      -- Keep the existing hold until the administrator charges or waives it.
      new.pair_charge_pending := true;
      new.pair_charge_on := class_day;
    elsif transition_charge then
      consume := true;
      if new.status in ('attended', 'cancelled') then activation_date := class_day; end if;
    end if;
    if consume then new.membership_charged := true; end if;
    if old.refunded_at is null and new.refunded_at is not null then
      if not old.membership_charged then raise exception 'No membership charge to refund' using errcode = 'HF007'; end if;
      update public.memberships set remaining_sessions = remaining_sessions + 1
      where id = old.membership_id and remaining_sessions < total_sessions;
      if not found then raise exception 'Refund exceeds membership total' using errcode = 'HF008'; end if;
    end if;
  elsif tg_op = 'INSERT' then
    new.seat_units := case when class_kind = 'pair' then 2 else 1 end;
    if class_kind <> 'pair' and new.guest_note is not null then
      raise exception 'Guest notes are only available for pair bookings' using errcode = '23514';
    end if;
    if new.membership_id is not null and new.status <> 'confirmed' then
      raise exception 'Confirm a membership booking before settling it' using errcode = '23514';
    end if;
    if new.membership_charged or new.refunded_at is not null or new.pair_charge_pending or new.pair_settlement is not null then
      raise exception 'Membership charges require a booking transition' using errcode = '23514';
    end if;
  end if;

  if tg_op <> 'INSERT' and (old.status = 'confirmed' or old.pair_charge_pending) then previous_id := old.membership_id; end if;
  if tg_op <> 'DELETE' and (new.status = 'confirmed' or new.pair_charge_pending) then next_id := new.membership_id; end if;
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

create or replace function public.create_booking(p_class_id uuid, p_client_id uuid, p_guest_note text)
returns public.bookings language plpgsql security definer set search_path = ''
as $$
declare
  v_admin boolean := harmony_private.is_admin();
  v_client_id uuid;
  v_class public.classes;
  v_booking public.bookings;
  v_service public.services;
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
  select s.* into v_service from public.services s where s.id = v_class.service_id and s.active for share;
  if not found then raise exception 'Service is disabled' using errcode = 'HF018'; end if;
  if v_service.admin_only and not v_admin then
    raise exception 'Only an administrator can book this service' using errcode = 'HF021';
  end if;
  if v_class.kind = 'pair' and v_class.legacy_pair_price then
    raise exception 'Create a new pair session with a confirmed price for two' using errcode = 'HF024';
  end if;
  if p_guest_note is not null and (v_class.kind <> 'pair' or length(btrim(p_guest_note)) > 250) then
    raise exception 'Invalid guest note' using errcode = '23514';
  end if;
  if v_class.starts_at <= clock_timestamp() then
    raise exception 'Class has already started' using errcode = 'HF003';
  end if;
  if exists (select 1 from public.bookings where client_id = v_client_id and class_id = p_class_id
             and (status in ('pending', 'confirmed', 'attended', 'no_show') or
               (v_class.kind = 'pair' and (pair_charge_pending or (membership_charged and refunded_at is null))))) then
    raise exception 'Client already has an active booking' using errcode = '23505';
  end if;
  if v_class.occupied_seats + (case when v_class.kind = 'pair' then 2 else 1 end) > v_class.capacity then
    raise exception 'Class is full' using errcode = '23514';
  end if;

  -- Evaluate the client's current eligibility on every attempt.
  v_membership_id := harmony_private.group_membership(v_client_id, p_class_id);
  insert into public.bookings (client_id, class_id, status, membership_id, guest_note)
    values (v_client_id, p_class_id, case when v_membership_id is null then 'pending' else 'confirmed' end,
            v_membership_id, nullif(btrim(p_guest_note), '')) returning * into v_booking;
  return v_booking;
end;
$$;

create or replace function public.create_booking(p_class_id uuid, p_client_id uuid default null)
returns public.bookings language sql security definer set search_path = ''
as $$
  select * from public.create_booking(p_class_id, p_client_id, null::text);
$$;
revoke all on function public.create_booking(uuid,uuid,text) from public, anon, authenticated;
grant execute on function public.create_booking(uuid,uuid,text) to authenticated;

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
  if v_class.kind = 'pair' and p_action in ('approve','attend','no-show')
     and harmony_private.pair_booking_has_conflict(v_booking.class_id, v_booking.id) then
    raise exception 'Legacy pair bookings need manual resolution' using errcode = 'HF022';
  end if;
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
    pair_approved_by = case when v_class.kind = 'pair' and v_status = 'confirmed' then auth.uid() else pair_approved_by end,
    pair_approved_at = case when v_class.kind = 'pair' and v_status = 'confirmed' then v_decision_time else pair_approved_at end,
    pair_outcome_by = case when v_class.kind = 'pair' and v_status <> 'confirmed' then auth.uid() else pair_outcome_by end,
    pair_outcome_at = case when v_class.kind = 'pair' and v_status <> 'confirmed' then v_decision_time else pair_outcome_at end,
    cancellation_source = case when v_status = 'cancelled' then
      case when v_admin then 'admin' else 'client' end
    end
    where id = p_booking_id returning * into v_booking;
  return v_booking;
end;
$$;

create function public.settle_pair_booking(p_booking_id uuid, p_decision text)
returns public.bookings language plpgsql security definer set search_path = ''
as $$
declare
  v_booking public.bookings;
  v_class public.classes;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Pair settlement access denied' using errcode = '42501';
  end if;
  if p_decision is null or p_decision not in ('charge','waive') then
    raise exception 'Invalid settlement decision' using errcode = 'HF023';
  end if;
  select * into v_booking from public.bookings where id = p_booking_id;
  if not found then raise exception 'Booking not found' using errcode = 'HF023'; end if;
  perform 1 from public.clients where id = v_booking.client_id for no key update;
  select * into v_class from public.classes where id = v_booking.class_id for update;
  select * into v_booking from public.bookings where id = p_booking_id for update;
  if v_class.kind <> 'pair' or not v_booking.pair_charge_pending
     or (p_decision = 'charge' and v_class.status <> 'scheduled') then
    raise exception 'Pair settlement is unavailable' using errcode = 'HF023';
  end if;
  if p_decision = 'charge' and harmony_private.pair_booking_has_conflict(v_booking.class_id, v_booking.id) then
    raise exception 'Legacy pair bookings need manual resolution' using errcode = 'HF022';
  end if;
  if p_decision = 'charge' and exists (
    select 1 from public.bookings b where b.id <> v_booking.id and b.class_id = v_booking.class_id
      and b.client_id = v_booking.client_id and b.membership_charged and b.refunded_at is null
  ) then
    raise exception 'Client already has a charge for this pair session' using errcode = 'HF023';
  end if;
  update public.bookings set pair_settlement = p_decision, pair_settled_at = clock_timestamp(), pair_settled_by = auth.uid()
  where id = p_booking_id returning * into v_booking;
  return v_booking;
end;
$$;
revoke all on function public.settle_pair_booking(uuid,text) from public, anon, authenticated;
grant execute on function public.settle_pair_booking(uuid,text) to authenticated;

create or replace function harmony_private.cancel_class_bookings()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  update public.bookings set status = 'cancelled', cancellation_source = 'class', late_cancellation = false,
    pair_outcome_by = case when new.kind = 'pair' then auth.uid() else pair_outcome_by end,
    pair_outcome_at = case when new.kind = 'pair' then clock_timestamp() else pair_outcome_at end
  where class_id = new.id and status in ('pending','confirmed');
  -- Keep historical attendance and cancellation statuses and add a refund entry.
  update public.bookings set refunded_at = clock_timestamp(), refund_source = 'class', refund_reason = 'Studio cancelled the class'
  where class_id = new.id and new.kind <> 'pair' and membership_charged and refunded_at is null;
  return null;
end;
$$;

create or replace function public.refund_studio_booking(p_booking_id uuid, p_reason text)
returns public.bookings language plpgsql security definer set search_path = ''
as $$
declare
  v_booking public.bookings;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Refund access denied' using errcode = '42501';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'Refund reason is required' using errcode = 'HF009';
  end if;
  select * into v_booking from public.bookings where id = p_booking_id;
  if not found then raise exception 'Booking not found' using errcode = 'HF007'; end if;
  perform 1 from public.clients where id = v_booking.client_id for no key update;
  perform 1 from public.classes where id = v_booking.class_id for update;
  update public.bookings set refunded_at = clock_timestamp(), refund_source = 'admin', refund_reason = btrim(p_reason), refunded_by = auth.uid()
  where id = p_booking_id and membership_charged and refunded_at is null
  returning * into v_booking;
  if not found then raise exception 'No charge or already refunded' using errcode = 'HF007'; end if;
  return v_booking;
end;
$$;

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
    where b.membership_id = new.id and (b.status = 'confirmed' or b.pair_charge_pending)
      and not harmony_private.membership_covers_class(new.direction, new.starts_on, new.expires_on,
        s.direction, coalesce(b.pair_charge_on, (c.starts_at at time zone 'Europe/Belgrade')::date))
  ) then
    raise exception 'Membership period conflicts with existing reservations' using errcode = 'HF002';
  end if;
  return new;
end;
$$;

create or replace function public.manage_membership_freeze(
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
    'date', coalesce(b.pair_charge_on, d.local_start::date),
    'time', case when b.pair_charge_on is null or b.pair_charge_on = d.local_start::date
      then to_char(d.local_start, 'HH24:MI') end)
    order by c.starts_at, b.id) into v_conflicts
  from public.bookings b
  join public.classes c on c.id = b.class_id
  join public.services s on s.id = c.service_id
  cross join lateral (select c.starts_at at time zone 'Europe/Belgrade' as local_start) d
  where b.membership_id = p_membership_id and (b.status = 'confirmed' or b.pair_charge_pending)
    and v_conflict_period @> coalesce(b.pair_charge_on, d.local_start::date);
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
      from (select id, direction, name, description, duration_minutes, price_amount, currency, active, kind, max_capacity, booking_policy, free_cancellation_hours, schedule_color, admin_only from public.services s where true) item
    ), '[]'::jsonb),
    'classes', coalesce((
      select jsonb_agg(to_jsonb(item) order by starts_at, id)
      from (select id, trainer_id, service_id, starts_at, kind, capacity, occupied_seats, status, duration_minutes, free_cancellation_hours, booking_policy, price_amount, currency, schedule_color, max_capacity, legacy_pair_price from public.classes c where true) item
    ), '[]'::jsonb),
    'bookings', coalesce((
      select jsonb_agg(to_jsonb(item) order by created_at desc, id desc)
      from (select id, client_id, class_id, status, cancellation_source, membership_id, late_cancellation, membership_charged, refunded_at,
                   refund_source, guest_note, pair_charge_pending, pair_settlement, pair_settled_at, case when p_admin then refund_reason end as refund_reason, created_at from public.bookings b where p_admin or b.client_id = v_client_id) item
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

notify pgrst, 'reload schema';
commit;
