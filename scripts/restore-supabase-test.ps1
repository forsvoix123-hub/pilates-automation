[CmdletBinding()]
param(
    [ValidateSet('Archive','Check','Restore')] [string] $Mode = 'Archive',
    [string] $ArchiveFolder = 'C:\Users\chees\HarmonyBackups\harmony-20261201-130307-93caf7e4',
    [string] $TargetProjectRef,
    [string] $DbHost,
    [string] $RootCertificate,
    [string] $ConfirmProjectRef,
    [switch] $ConfirmSyntheticData
)

$ErrorActionPreference = 'Stop'
$sourceRef = 'tkhpnqvkecjqqpeukycg'
$bin = 'C:\Users\chees\PostgreSQL17\bin'
$restore = Join-Path $bin 'pg_restore.exe'
$psql = Join-Path $bin 'psql.exe'
foreach ($tool in @($restore,$psql)) {
    $version = & $tool --version
    if ($LASTEXITCODE -ne 0 -or $version -notmatch '\b17\.12\b') { throw 'PostgreSQL 17.12 tools required.' }
}
$folder = (Resolve-Path -LiteralPath $ArchiveFolder).ProviderPath
$backupRoot = 'C:\Users\chees\HarmonyBackups\'
if (-not ($folder.TrimEnd('\') + '\').StartsWith($backupRoot,[StringComparison]::OrdinalIgnoreCase) -or
    ((Get-Item -LiteralPath $folder).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Use a protected archive folder under HarmonyBackups.'
}
$files = @('database.pgdump','roles.csv','role-memberships.csv','extensions.csv','archive-index.txt')
$manifest = Get-Content -LiteralPath (Join-Path $folder 'sha256.json') -Raw | ConvertFrom-Json
if ($manifest.Count -ne $files.Count) { throw 'Backup manifest is incomplete.' }
foreach ($name in $files) {
    $entries = @($manifest | Where-Object { $_.File -ceq $name })
    $asset = Get-Item -LiteralPath (Join-Path $folder $name)
    if ($asset.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Archive files cannot be links.' }
    if ($entries.Count -ne 1 -or (Get-FileHash -LiteralPath $asset.FullName -Algorithm SHA256).Hash -ne $entries[0].Hash) {
        throw 'Archive checksum verification failed.'
    }
}
$archive = Join-Path $folder 'database.pgdump'
$app = @('--schema=public','--schema=harmony_private')
$auth = @('--schema=auth','--table=users','--table=identities')
& $restore --file NUL $archive 2>$null
if ($LASTEXITCODE -ne 0) { throw 'Archive cannot be read in full.' }
Write-Output 'Archive readable. All five checksums verified.'
if ($Mode -eq 'Archive') { return }

if ($TargetProjectRef -cnotmatch '^[a-z]{20}$' -or $TargetProjectRef -eq $sourceRef -or $ConfirmProjectRef -cne $TargetProjectRef) {
    throw 'Supply the confirmed London test project ref. The source project is forbidden.'
}
if ($DbHost -cnotmatch '^aws-\d+-eu-west-2\.pooler\.supabase\.com$' -and $DbHost -cne "db.$TargetProjectRef.supabase.co") {
    throw 'Use the London Session pooler hostname or the direct hostname for the target ref.'
}
if ($Mode -eq 'Restore' -and -not $ConfirmSyntheticData) {
    throw 'Restore blocked. The entire archive must be confirmed synthetic; real or unknown data require separate approval.'
}
$certificate = (Resolve-Path -LiteralPath $RootCertificate).ProviderPath
$user = if ($DbHost.StartsWith('db.')) { 'postgres' } else { "postgres.$TargetProjectRef" }
$ca = $certificate.Replace('\','/').Replace("'","\'")
$connection = "host=$DbHost port=5432 dbname=postgres user=$user sslmode=verify-full sslrootcert='$ca' connect_timeout=15"

# Use schema-only output to compare Auth columns. Never inspect archive data on stdout.
$ddl = & $restore @auth --section=pre-data --no-owner --file=- $archive 2>$null
if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect Auth schema.' }
$columns = @()
$table = $null
foreach ($line in $ddl) {
    if ($line -match '^CREATE TABLE auth\.(users|identities) \($') { $table = $Matches[1]; continue }
    if ($line -match '^\);') { $table = $null; continue }
    if ($table -and $line -match '^    ([a-z_]+) ((?:timestamp with time zone|character varying(?:\(\d+\))?|uuid|text|jsonb|boolean|smallint))(?=\s|,|$)') {
        $columns += @{ t=$table; n=$Matches[1]; typ=$Matches[2]; generated=$line.Contains(' GENERATED ALWAYS AS ') }
    } elseif ($table -and $line -cmatch '^    [a-z_]+\s') {
        throw 'Unsupported archive Auth column definition.'
    }
}
foreach ($name in @('users','identities')) {
    if (-not ($columns | Where-Object { $_.t -eq $name -and $_.n -eq 'id' })) { throw 'Incomplete archive Auth schema.' }
}
$extensions = @(Import-Csv -LiteralPath (Join-Path $folder 'extensions.csv') | ForEach-Object {
    if ($_.extname -notmatch '^[a-z0-9_-]+$' -or $_.nspname -notmatch '^[a-z0-9_]+$') { throw 'Invalid extension inventory.' }
    @{ n=$_.extname; s=$_.nspname }
})
$expected = ConvertTo-Json -InputObject $columns -Compress
$extJson = ConvertTo-Json -InputObject $extensions -Compress
$sqlTag = '$check$'
$check = @"
do $sqlTag
declare
  extension_issues text;
begin
  if current_database() <> 'postgres' or current_user <> 'postgres' then raise exception 'Wrong target role or database'; end if;
  if current_setting('server_version_num')::int / 10000 <> 17 then raise exception 'PostgreSQL 17 required'; end if;
  if exists (select 1 from pg_catalog.pg_namespace where nspname='harmony_private') then raise exception 'App schema exists'; end if;
  if exists (select 1 from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public' and c.relkind in ('r','p','v','m','S')
    and not exists (select 1 from pg_catalog.pg_depend d where d.classid='pg_class'::regclass and d.objid=c.oid and d.deptype='e'))
    or exists (select 1 from pg_catalog.pg_proc f join pg_catalog.pg_namespace n on n.oid=f.pronamespace
    where n.nspname='public' and not exists (select 1 from pg_catalog.pg_depend d where d.classid='pg_proc'::regclass and d.objid=f.oid and d.deptype='e'))
    then raise exception 'Public objects exist'; end if;
  if to_regclass('auth.users') is null or to_regclass('auth.identities') is null then raise exception 'Auth missing'; end if;
  if exists(select 1 from auth.users) or exists(select 1 from auth.identities) then raise exception 'Auth data already exists'; end if;
  select string_agg(
    format('%I: expected schema %I; %s', x.n, x.s,
      case when e.oid is null then 'not installed'
        else format('installed in %I (version %s)', ns.nspname, e.extversion) end),
    E'\n' order by x.n
  ) into extension_issues
  from jsonb_to_recordset('$extJson') x(n text,s text)
  left join pg_catalog.pg_extension e on e.extname=x.n
  left join pg_catalog.pg_namespace ns on ns.oid=e.extnamespace
  where ns.nspname is distinct from x.s;
  if extension_issues is not null then
    raise exception 'Target extension preflight failed' using detail = extension_issues;
  end if;
  if exists(select 1 from unnest(array['anon','authenticated','service_role']) r(name)
    where not exists(select 1 from pg_roles p where p.rolname=r.name)) then raise exception 'Platform roles missing'; end if;
  if exists(select 1 from jsonb_to_recordset('$expected') x(t text,n text,typ text,generated boolean)
    where not exists(select 1 from pg_attribute a where a.attrelid=to_regclass('auth.'||x.t)
      and a.attnum>0 and not a.attisdropped and a.attname=x.n and format_type(a.atttypid,a.atttypmod)=x.typ
      and (a.attgenerated <> '')=x.generated))
    or exists(select 1 from pg_attribute a where a.attrelid in ('auth.users'::regclass,'auth.identities'::regclass)
      and a.attnum>0 and not a.attisdropped and a.attnotnull and not (a.atthasdef or a.attidentity <> '')
      and not exists(select 1 from jsonb_to_recordset('$expected') x(t text,n text)
        where a.attrelid=to_regclass('auth.'||x.t) and a.attname=x.n))
    then raise exception 'Auth columns incompatible'; end if;
end;
$sqlTag;
"@

function Invoke-TargetCheck {
    # Windows PowerShell can alter embedded quotes/newlines in native arguments.
    # Write metadata-only SQL as UTF-8 without a BOM instead.
    $checkFile = New-TemporaryFile
    try {
        [IO.File]::WriteAllText($checkFile.FullName, "BEGIN READ ONLY;`r`n$check`r`nROLLBACK;`r`n", [Text.UTF8Encoding]::new($false))
        Write-Host 'Enter the TEST database password at the PostgreSQL prompt.'
        & $psql -X -q -W -v ON_ERROR_STOP=1 -d $connection -f $checkFile.FullName
        if ($LASTEXITCODE -ne 0) { throw 'Test target preflight failed.' }
    } finally {
        Remove-Item -LiteralPath $checkFile.FullName -Force
    }
}

function New-AppPostDataList([string] $Path) {
    $toc = & $restore --list $archive 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read the restore archive index.' }
    $excluded = 0
    $selection = foreach ($entry in $toc) {
        # These defaults belong to a Supabase-managed role in the target.
        # Keep ordinary ACLs and the defaults owned by postgres.
        if ($entry -cmatch '^\d+; \d+ \d+ DEFAULT ACL public DEFAULT PRIVILEGES FOR (SEQUENCES|FUNCTIONS|TABLES) supabase_admin$') {
            $excluded++
            "; $entry"
        } else {
            $entry
        }
    }
    [IO.File]::WriteAllLines($Path, [string[]]$selection, [Text.UTF8Encoding]::new($false))
    Write-Host "Preserved target-managed defaults: $excluded archive entries skipped."
}

Invoke-TargetCheck
Write-Output 'Test target preflight passed.'
if ($Mode -eq 'Check') { return }

# Only explicitly classified synthetic data can reach this branch.
$scratch = Join-Path $folder ('restore-work-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $scratch | Out-Null
$paths = @()
try {
    $setup = Join-Path $scratch 'setup.sql'
    $paths += $setup
    $postList = Join-Path $scratch 'post.list'
    $paths += $postList
    New-AppPostDataList $postList
    @"
$check
create schema harmony_private;
revoke all on schema harmony_private from public,anon,authenticated;
grant usage on schema harmony_private to authenticated;
alter default privileges in schema public revoke all on tables from anon,authenticated,service_role;
alter default privileges in schema public revoke all on functions from anon,authenticated,service_role;
alter default privileges in schema public revoke all on sequences from anon,authenticated,service_role;
"@ | Set-Content -LiteralPath $setup -Encoding Ascii
    $steps = @(
        @{ File='pre.sql'; Options=($app + '--section=pre-data') },
        # A combined selection follows archive order, which can put identities first.
        @{ File='auth-users.sql'; Options=@('--schema=auth','--table=users','--data-only') },
        @{ File='auth-identities.sql'; Options=@('--schema=auth','--table=identities','--data-only') },
        @{ File='data.sql'; Options=($app + '--section=data') },
        @{ File='post.sql'; Options=($app + @('--section=post-data','--use-list',$postList)) }
    )
    $arguments = @('-f',$setup)
    foreach ($step in $steps) {
        $path = Join-Path $scratch $step.File
        $paths += $path
        $options = $step.Options
        & $restore @options --no-owner --file $path $archive 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Restore selection failed before writing to the target.' }
        $arguments += @('-f',$path)
    }
    Write-Host 'Enter the TEST database password again to run the single restore transaction.'
    & $psql -X -q -W -v ON_ERROR_STOP=1 --single-transaction -d $connection -o NUL @arguments 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Restore transaction failed. Database error details were suppressed.' }
    Write-Output 'Test restore committed. Run the readiness diagnostic and verify login separately.'
} finally {
    foreach ($path in $paths) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    Remove-Item -LiteralPath $scratch
}
