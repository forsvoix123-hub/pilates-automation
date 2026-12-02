-- Run only in the restored test project. Returns aggregate counts, no personal data.
select jsonb_build_object(
  'row_counts', jsonb_build_object(
    'auth_users', (select count(*) from auth.users),
    'auth_identities', (select count(*) from auth.identities),
    'clients', (select count(*) from public.clients),
    'bookings', (select count(*) from public.bookings),
    'memberships', (select count(*) from public.memberships),
    'classes', (select count(*) from public.classes),
    'admin_grants', (select count(*) from harmony_private.admin_users),
    'invitations', (select count(*) from harmony_private.client_invitations)
  ),
  'bookings_by_status', (select jsonb_object_agg(status, total) from (
    select status, count(*) as total from public.bookings group by status
  ) b),
  'classes_by_kind_and_status', (select jsonb_object_agg(kind || '/' || status, total) from (
    select kind, status, count(*) as total from public.classes group by kind, status
  ) c),
  'schedule_templates', (select count(*) from harmony_private.schedule_templates),
  'classes_from_templates', (select count(*) from public.classes where template_id is not null),
  'memberships_with_plan', (select count(*) from public.memberships where plan_id is not null),
  'membership_freezes', (select count(*) from public.membership_freezes),
  'memberships_with_invalid_balance', (select count(*) from public.memberships
    where reserved_sessions < 0 or reserved_sessions > remaining_sessions or remaining_sessions > total_sessions),
  'linked_clients', (select count(*) from public.clients where auth_user_id is not null),
  'orphan_client_links', (select count(*) from public.clients c left join auth.users u on u.id = c.auth_user_id
    where c.auth_user_id is not null and u.id is null),
  'orphan_admin_links', (select count(*) from harmony_private.admin_users a left join auth.users u on u.id = a.user_id
    where u.id is null),
  'orphan_identities', (select count(*) from auth.identities i left join auth.users u on u.id = i.user_id
    where u.id is null)
) as restored_data;
