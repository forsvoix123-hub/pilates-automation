begin;

create table harmony_private.client_invitations (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id),
  email text not null,
  token_hash bytea not null unique,
  created_at timestamptz not null,
  expires_at timestamptz not null,
  created_by uuid not null,
  revoked_at timestamptz,
  revoked_by uuid,
  used_at timestamptz,
  used_by uuid,
  check (revoked_at is null or used_at is null)
);
create unique index client_invitations_one_open on harmony_private.client_invitations(client_id)
where revoked_at is null and used_at is null;
create index client_invitations_history on harmony_private.client_invitations(client_id, created_at desc);
alter table harmony_private.client_invitations enable row level security;
revoke all on harmony_private.client_invitations from public, anon, authenticated;

-- A user can only be linked by redemption (or an explicit database-owner repair).
revoke insert, update on public.clients from public, anon, authenticated;
grant insert (name, email) on public.clients to authenticated;

create function harmony_private.invitation_email(p_value text)
returns text language sql immutable set search_path = ''
as $$
  select case when length(btrim(p_value)) <= 254 and btrim(p_value) ~ '^[^[:space:]@]+@[^[:space:]@]+$'
    then lower(btrim(p_value)) end;
$$;
revoke all on function harmony_private.invitation_email(text) from public, anon, authenticated;

create function public.manage_studio_client_invitation(p_client_id uuid, p_action text, p_email text default null)
returns table (token text, expires_at timestamptz)
language plpgsql security definer set search_path = ''
as $$
declare
  v_client public.clients;
  v_email text;
  v_token text;
  v_now timestamptz;
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Invitation management denied' using errcode = '42501';
  end if;
  if p_action is null or p_action not in ('issue','revoke','email') then
    raise exception 'Invalid invitation action' using errcode = '22023';
  end if;
  select * into v_client from public.clients c where c.id = p_client_id for update;
  if not found or v_client.auth_user_id is not null then
    raise exception 'Client already linked or unavailable' using errcode = 'HF026';
  end if;
  v_now := clock_timestamp();
  if p_action in ('issue','email') then
    v_email := harmony_private.invitation_email(case when p_action = 'email' then p_email else v_client.email end);
    if v_email is null then raise exception 'Valid client email required' using errcode = 'HF027'; end if;
    if exists (select 1 from public.clients c where c.id <> p_client_id
        and harmony_private.invitation_email(c.email) = v_email)
      or exists (select 1 from auth.users u where harmony_private.invitation_email(u.email) = v_email
        and (exists (select 1 from harmony_private.admin_users a where a.user_id = u.id)
          or exists (select 1 from public.clients c where c.auth_user_id = u.id))) then
      raise exception 'Conflicting email; manual review required' using errcode = 'HF026';
    end if;
    if p_action = 'email' and v_client.email = v_email then return; end if;
  end if;

  update harmony_private.client_invitations i set revoked_at = v_now, revoked_by = auth.uid()
  where i.client_id = p_client_id and i.revoked_at is null and i.used_at is null;
  if p_action = 'email' then
    update public.clients set email = v_email where id = p_client_id;
  elsif p_action = 'issue' then
    v_token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into harmony_private.client_invitations (client_id,email,token_hash,created_at,expires_at,created_by)
    values (p_client_id, v_email, sha256(convert_to(v_token, 'UTF8')), v_now, v_now + interval '48 hours', auth.uid());
    return query select v_token, v_now + interval '48 hours';
  end if;
end;
$$;

create function public.check_studio_client_invitation(p_token text, p_email text)
returns boolean language sql stable security definer set search_path = ''
as $$
  select p_token ~ '^[0-9a-f]{64}$' and exists (
    select 1 from harmony_private.client_invitations i join public.clients c on c.id = i.client_id
    where i.token_hash = sha256(convert_to(p_token, 'UTF8'))
      and i.email = harmony_private.invitation_email(p_email)
      and i.email = harmony_private.invitation_email(c.email)
      and c.auth_user_id is null and i.used_at is null and i.revoked_at is null and i.expires_at > now()
  );
$$;

create function public.redeem_studio_client_invitation(p_token text)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_email text;
  v_hash bytea;
  v_client public.clients;
  v_invite harmony_private.client_invitations;
  v_claims jsonb := auth.jwt();
  v_now timestamptz;
begin
  if v_user is null or harmony_private.is_admin() then
    raise exception 'Client activation denied' using errcode = '42501';
  end if;
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then
    raise exception 'Invitation unavailable' using errcode = 'HF028';
  end if;
  v_hash := sha256(convert_to(p_token, 'UTF8'));
  select * into v_invite from harmony_private.client_invitations i where i.token_hash = v_hash;
  if not found then raise exception 'Invitation unavailable' using errcode = 'HF028'; end if;

  -- Keep the same lock order as issue/revoke, and re-read after acquiring it.
  select * into v_client from public.clients c where c.id = v_invite.client_id for update;
  select * into v_invite from harmony_private.client_invitations i where i.token_hash = v_hash for update;
  v_now := clock_timestamp();
  if v_invite.used_at is not null or v_invite.revoked_at is not null or v_invite.expires_at <= v_now then
    raise exception 'Invitation unavailable' using errcode = 'HF028';
  end if;
  if v_client.auth_user_id is not null or v_invite.email is distinct from harmony_private.invitation_email(v_client.email) then
    raise exception 'Conflicting client; manual review required' using errcode = 'HF026';
  end if;

  -- Serialize simultaneous attempts to link the same account to different cards.
  select harmony_private.invitation_email(u.email) into v_email
  from auth.users u where u.id = v_user and u.email_confirmed_at is not null and coalesce(u.phone, '') = ''
  for no key update;
  if v_email is distinct from v_invite.email or v_email is distinct from harmony_private.invitation_email(v_claims ->> 'email')
    or not coalesce(v_claims @? '$.amr[*] ? (@.method == "otp")', false)
    or not exists (
      select 1 from jsonb_path_query(v_claims, '$.amr[*] ? (@.method == "otp").timestamp') t(value)
      where jsonb_typeof(t.value) = 'number' and (t.value #>> '{}')::numeric
        between extract(epoch from v_now - interval '10 minutes') and extract(epoch from v_now + interval '5 seconds')
    ) then
    raise exception 'Recent email confirmation required' using errcode = 'HF029';
  end if;
  if exists (select 1 from public.clients c where c.id <> v_client.id
      and (c.auth_user_id = v_user or harmony_private.invitation_email(c.email) = v_email)) then
    raise exception 'Conflicting account; manual review required' using errcode = 'HF026';
  end if;
  update public.clients set auth_user_id = v_user where id = v_client.id;
  update harmony_private.client_invitations set used_at = v_now, used_by = v_user where id = v_invite.id;
  return v_client.id;
exception when unique_violation then
  raise exception 'Conflicting account; manual review required' using errcode = 'HF026';
end;
$$;

create function public.list_studio_client_access()
returns table (client_id uuid, status text, expires_at timestamptz)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not harmony_private.is_admin() then
    raise exception 'Client access status denied' using errcode = '42501';
  end if;
  return query
  select c.id, case
    when c.auth_user_id is not null then 'activated'
    when i.id is null then 'not_invited'
    when i.revoked_at is not null then 'revoked'
    when i.expires_at <= now() then 'expired'
    else 'invited'
  end, case when c.auth_user_id is null then i.expires_at end
  from public.clients c left join lateral (
    select x.id,x.expires_at,x.revoked_at from harmony_private.client_invitations x
    where x.client_id = c.id and x.used_at is null order by x.created_at desc,x.id desc limit 1
  ) i on true;
end;
$$;

revoke all on function public.manage_studio_client_invitation(uuid,text,text),
  public.redeem_studio_client_invitation(text), public.check_studio_client_invitation(text,text),
  public.list_studio_client_access() from public, anon, authenticated;
grant execute on function public.manage_studio_client_invitation(uuid,text,text),
  public.redeem_studio_client_invitation(text), public.list_studio_client_access() to authenticated;
grant execute on function public.check_studio_client_invitation(text,text) to anon, authenticated;

notify pgrst, 'reload schema';
commit;
