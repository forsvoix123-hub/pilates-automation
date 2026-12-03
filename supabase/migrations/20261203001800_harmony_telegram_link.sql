begin;

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- Provision one 32-byte signing key per environment separately from this migration.
create table harmony_private.telegram_link_config (
  singleton boolean primary key default true check (singleton),
  signing_key bytea not null check (octet_length(signing_key) = 32)
);
create table harmony_private.telegram_link_requests (
  fingerprint text primary key check (fingerprint ~ '^[a-f0-9]{64}$'),
  expires_at timestamptz not null
);
create index telegram_link_requests_expiration on harmony_private.telegram_link_requests (expires_at);
create table harmony_private.telegram_links (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id),
  telegram_id bigint not null check (telegram_id > 0 and telegram_id < 4503599627370496),
  linked_by uuid not null,
  linked_at timestamptz not null default clock_timestamp(),
  revoked_at timestamptz,
  revoked_by uuid,
  check ((revoked_at is null) = (revoked_by is null))
);
create unique index telegram_active_client on harmony_private.telegram_links (client_id) where revoked_at is null;
create unique index telegram_active_identity on harmony_private.telegram_links (telegram_id) where revoked_at is null;

alter table harmony_private.telegram_link_config enable row level security;
alter table harmony_private.telegram_link_requests enable row level security;
alter table harmony_private.telegram_links enable row level security;
revoke all on harmony_private.telegram_link_config, harmony_private.telegram_link_requests,
  harmony_private.telegram_links from public, anon, authenticated;

create function harmony_private.telegram_link_client() returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_client uuid;
  v_epoch numeric;
begin
  if v_uid is null or harmony_private.is_admin() then
    raise exception 'Client account required' using errcode = '42501';
  end if;
  select c.id into v_client from public.clients c
    join auth.users u on u.id = c.auth_user_id and u.email_confirmed_at is not null
    where c.auth_user_id = v_uid for no key update of c;
  if v_client is null then raise exception 'Confirmed client required' using errcode = '42501'; end if;
  v_epoch := extract(epoch from clock_timestamp());
  if not exists (
    select 1 from jsonb_path_query(auth.jwt(), '$.amr[*] ? (@.method == "password").timestamp') t(value)
    where case when jsonb_typeof(t.value) = 'number' then
      (t.value #>> '{}')::numeric between v_epoch - 600 and v_epoch + 5 else false end
  ) then raise exception 'Recent password sign-in required' using errcode = 'HF036'; end if;
  return v_client;
end;
$$;

create function public.link_studio_telegram(p_telegram_id bigint, p_issued bigint, p_fingerprint text, p_signature text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_client uuid := harmony_private.telegram_link_client();
  v_epoch bigint := floor(extract(epoch from clock_timestamp()));
  v_key bytea;
  v_schema text;
  v_expected bytea;
begin
  if p_telegram_id is null or p_telegram_id <= 0 or p_telegram_id >= 4503599627370496
    or p_issued is null or p_issued <= v_epoch - 300 or p_issued > v_epoch + 5
    or p_fingerprint is null or p_fingerprint !~ '^[a-f0-9]{64}$'
    or p_signature is null or p_signature !~ '^[a-f0-9]{64}$' then
    raise exception 'Invalid or expired Telegram proof' using errcode = 'HF037';
  end if;
  select signing_key into v_key from harmony_private.telegram_link_config where singleton;
  select n.nspname into v_schema from pg_extension e join pg_namespace n on n.oid = e.extnamespace
    where e.extname = 'pgcrypto';
  if v_key is null or v_schema is null then
    raise exception 'Telegram linking unavailable' using errcode = 'HF039';
  end if;
  execute format('select %I.hmac($1,$2,''sha256'')', v_schema) into v_expected using
    convert_to(format('harmony-telegram-link-v1:%s:%s:%s:%s', auth.uid(), p_telegram_id, p_issued, p_fingerprint), 'UTF8'), v_key;
  -- Compare hashes of the MACs so a byte-by-byte timing oracle cannot recover the MAC.
  if sha256(v_expected) <> sha256(decode(p_signature,'hex')) then
    raise exception 'Invalid Telegram proof' using errcode = 'HF037';
  end if;

  delete from harmony_private.telegram_link_requests where expires_at <= clock_timestamp();
  insert into harmony_private.telegram_link_requests (fingerprint,expires_at)
    values (p_fingerprint,to_timestamp(p_issued + 300)) on conflict do nothing;
  if not found then raise exception 'Telegram proof already used' using errcode = 'HF037'; end if;
  -- Check the deadline again after waiting for any conflicting transaction.
  if to_timestamp(p_issued + 300) <= clock_timestamp() then
    raise exception 'Expired Telegram proof' using errcode = 'HF037';
  end if;
  insert into harmony_private.telegram_links (client_id,telegram_id,linked_by)
    values (v_client,p_telegram_id,auth.uid());
  if to_timestamp(p_issued + 300) <= clock_timestamp() then
    raise exception 'Expired Telegram proof' using errcode = 'HF037';
  end if;
exception when unique_violation then
  raise exception 'Telegram or client already linked' using errcode = 'HF038';
end;
$$;

create function public.unlink_studio_telegram() returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_client uuid := harmony_private.telegram_link_client();
begin
  update harmony_private.telegram_links set revoked_at = clock_timestamp(), revoked_by = auth.uid()
    where client_id = v_client and revoked_at is null;
end;
$$;

create function public.list_studio_telegram_status(p_admin boolean default false)
returns table (client_id uuid, linked boolean)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or p_admin is null or (p_admin and not harmony_private.is_admin()) then
    raise exception 'Telegram status denied' using errcode = '42501';
  end if;
  return query
    select c.id, exists (select 1 from harmony_private.telegram_links l where l.client_id = c.id and l.revoked_at is null)
    from public.clients c where p_admin or c.auth_user_id = auth.uid();
end;
$$;

revoke all on function harmony_private.telegram_link_client() from public, anon, authenticated;
revoke all on function public.link_studio_telegram(bigint,bigint,text,text),
  public.unlink_studio_telegram(), public.list_studio_telegram_status(boolean) from public, anon, authenticated;
grant execute on function public.link_studio_telegram(bigint,bigint,text,text),
  public.unlink_studio_telegram(), public.list_studio_telegram_status(boolean) to authenticated;

notify pgrst, 'reload schema';
commit;
