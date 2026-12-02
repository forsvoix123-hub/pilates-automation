-- Read-only. Run as project owner after the approved migrations.
with expected_tables(schema_name, table_name) as (values
  ('public','clients'), ('public','trainers'), ('public','trainer_services'),
  ('public','services'), ('public','classes'), ('public','bookings'),
  ('public','memberships'), ('public','membership_plans'), ('public','membership_plan_services'),
  ('public','membership_freezes'), ('public','studio_settings'),
  ('harmony_private','admin_users'), ('harmony_private','client_invitations'), ('harmony_private','schedule_templates')
), expected_functions(signature, anonymous_allowed) as (values
  ('public.is_studio_admin()',false), ('public.load_studio_snapshot(boolean)',false),
  ('public.create_booking(uuid,uuid)',false), ('public.create_booking(uuid,uuid,text)',false),
  ('public.change_booking(uuid,text,uuid)',false), ('public.refund_studio_booking(uuid,text)',false),
  ('public.manage_membership_freeze(uuid,date,date,uuid)',false),
  ('public.issue_studio_membership_from_plan(uuid,uuid,text)',false), ('public.settle_pair_booking(uuid,text)',false),
  ('public.manage_studio_client_invitation(uuid,text,text)',false), ('public.redeem_studio_client_invitation(text)',false),
  ('public.check_studio_client_invitation(text,text)',true),
  ('public.preview_schedule_template(uuid,date,integer)',false),
  ('public.generate_schedule_template(uuid,date,integer,jsonb)',false),
  ('public.edit_studio_class(uuid,uuid,uuid,timestamp with time zone,text,integer,text)',false)
), tables as (
  select e.schema_name, e.table_name, c.oid is not null as present,
    coalesce(c.relrowsecurity,false) as rls_enabled,
    (select count(*) from pg_catalog.pg_policy p where p.polrelid=c.oid) as policy_count
  from expected_tables e
  left join pg_catalog.pg_namespace n on n.nspname=e.schema_name
  left join pg_catalog.pg_class c on c.relnamespace=n.oid and c.relname=e.table_name
), functions as (
  select e.signature, f.oid is not null as present, e.anonymous_allowed,
    case when f.oid is not null then has_function_privilege('anon',f.oid,'EXECUTE') end as anonymous_execute,
    case when f.oid is not null then has_function_privilege('authenticated',f.oid,'EXECUTE') end as authenticated_execute
  from expected_functions e cross join lateral (select to_regprocedure(e.signature) as oid) f
)
select jsonb_build_object(
  'tables', (select jsonb_agg(to_jsonb(t) order by t.schema_name,t.table_name) from tables t),
  'functions', (select jsonb_agg(to_jsonb(f) order by f.signature) from functions f),
  'direct_update_client_binding', has_column_privilege('authenticated','public.clients','auth_user_id','UPDATE'),
  'direct_edit_class_start', has_column_privilege('authenticated','public.classes','starts_at','UPDATE'),
  'trainer_overlap_constraint', exists (select 1 from pg_constraint where conrelid='public.classes'::regclass and conname='classes_trainer_no_overlap'),
  'template_occurrence_constraint', exists (select 1 from pg_constraint where conrelid='public.classes'::regclass and conname='classes_template_occurrence_unique'),
  'admin_count', (select count(*) from harmony_private.admin_users),
  'demo_auth_users', (select count(*) from auth.users where lower(email) in ('admin@example.com','client@example.com')),
  'demo_admin_grants', (select count(*) from harmony_private.admin_users a join auth.users u on u.id=a.user_id
    where lower(u.email) in ('admin@example.com','client@example.com'))
) as preview_readiness;
