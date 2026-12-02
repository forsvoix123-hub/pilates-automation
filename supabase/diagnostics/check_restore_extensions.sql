-- Read-only. Inventory from archive harmony-20261201-130307-93caf7e4.
with expected(extension_name, expected_schema, archive_version) as (values
  ('btree_gist', 'public', '1.7'),
  ('pg_stat_statements', 'extensions', '1.11'),
  ('pgcrypto', 'extensions', '1.3'),
  ('plpgsql', 'pg_catalog', '1.0'),
  ('supabase_vault', 'vault', '0.3.2'),
  ('uuid-ossp', 'extensions', '1.1')
)
select x.extension_name, x.expected_schema, ns.nspname as actual_schema,
       x.archive_version, e.extversion as installed_version,
       a.default_version as available_default_version,
       case when e.oid is null and a.name is null then 'missing_not_available'
            when e.oid is null then 'missing'
            when ns.nspname is distinct from x.expected_schema then 'schema_mismatch'
            else 'ok' end as status
from expected x
left join pg_catalog.pg_extension e on e.extname = x.extension_name
left join pg_catalog.pg_namespace ns on ns.oid = e.extnamespace
left join pg_catalog.pg_available_extensions a on a.name = x.extension_name
order by x.extension_name;
