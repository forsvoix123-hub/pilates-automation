-- Apply only when the read-only diagnostic confirms the deployed legacy guard.
-- No booking, membership balance, policy, or trigger settings are modified.
begin;

do $repair$
declare
  v_oid oid := to_regprocedure('harmony_private.validate_membership_period()');
  v_live text;
  v_legacy constant text := $legacy$
begin
  if auth.uid() is not null and (new.direction is null or new.starts_on is null or new.expires_on is null) then
    raise exception 'Membership requires a direction and both dates' using errcode = '23514';
  end if;
  if exists (
    select 1 from public.bookings b
    join public.classes c on c.id = b.class_id join public.services s on s.id = c.service_id
    where b.membership_id = new.id and b.status in ('confirmed', 'attended')
      and not harmony_private.membership_covers_class(new.direction, new.starts_on, new.expires_on,
        s.direction, (c.starts_at at time zone 'Europe/Belgrade')::date)
  ) then
    raise exception 'Membership period conflicts with existing reservations' using errcode = 'HF002';
  end if;
  return new;
end;
$legacy$;
  v_current constant text := $current$
begin
  if auth.uid() is not null and (new.direction is null or new.starts_on is null or new.expires_on is null) then
    raise exception 'Membership requires a direction and both dates' using errcode = '23514';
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
$current$;
begin
  if not exists (
    select 1 from pg_catalog.pg_trigger t
    where t.tgrelid = 'public.memberships'::regclass
      and t.tgname = 'memberships_validate_period' and t.tgfoid = v_oid and t.tgenabled in ('O','A')
  ) then
    raise exception 'Expected active membership period trigger was not found; inspect the diagnostic.';
  end if;

  select regexp_replace(p.prosrc, '[[:space:]]+', '', 'g') into v_live
  from pg_catalog.pg_proc p where p.oid = v_oid;
  if v_live = regexp_replace(v_current, '[[:space:]]+', '', 'g') then
    raise notice 'Membership period guard already checks only confirmed bookings.';
    return;
  end if;
  if v_live is distinct from regexp_replace(v_legacy, '[[:space:]]+', '', 'g') then
    raise exception 'The live guard is neither the known legacy nor current version; inspect it before editing.';
  end if;

  execute $ddl$
create or replace function harmony_private.validate_membership_period()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is not null and (new.direction is null or new.starts_on is null or new.expires_on is null) then
    raise exception 'Membership requires a direction and both dates' using errcode = '23514';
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
$ddl$;
  raise notice 'Membership period guard restored to the confirmed-only version.';
end;
$repair$;

commit;
