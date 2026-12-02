[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $DbHost,
    [Parameter(Mandatory)] [string] $DbUser,
    [Parameter(Mandatory)] [string] $BackupRoot,
    [Parameter(Mandatory)] [string] $RootCertificate,
    [string] $PgBin = 'C:\Program Files\PostgreSQL\16\bin'
)

$ErrorActionPreference = 'Stop'
if ($DbHost -notmatch '^(db\.[a-z0-9]+\.supabase\.co|[a-z0-9.-]+\.pooler\.supabase\.com)$' -or
    $DbUser -notmatch '^postgres(\.[a-z0-9]+)?$') {
    throw 'Use the hostname and postgres user from Supabase Connect, without a URL or password.'
}

$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')).TrimEnd('\') + '\'
$root = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $BackupRoot).ProviderPath).TrimEnd('\') + '\'
if ($root.StartsWith($repo, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Choose a backup directory outside the repository.'
}
$parent = Get-Item -LiteralPath $root
while ($null -ne $parent) {
    if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Choose a backup directory without junctions or symbolic links.'
    }
    $parent = $parent.Parent
}
$certificate = (Resolve-Path -LiteralPath $RootCertificate).ProviderPath
$pgDump = Join-Path $PgBin 'pg_dump.exe'
$pgRestore = Join-Path $PgBin 'pg_restore.exe'
$psql = Join-Path $PgBin 'psql.exe'
foreach ($program in @($pgDump, $pgRestore, $psql)) {
    if (-not (Test-Path -LiteralPath $program -PathType Leaf)) { throw "Missing PostgreSQL tool: $program" }
}

$previous = @{}
foreach ($name in @('PGSSLMODE', 'PGSSLROOTCERT', 'PGOPTIONS', 'PGCONNECT_TIMEOUT')) {
    $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
try {
    $env:PGSSLMODE = 'verify-full'
    $env:PGSSLROOTCERT = $certificate
    $env:PGOPTIONS = '-c default_transaction_read_only=on'
    $env:PGCONNECT_TIMEOUT = '15'
    $connection = @('-h', $DbHost, '-p', '5432', '-U', $DbUser, '-d', 'postgres', '-W')
    $serverMajor = & $psql @connection -X -qAt -v ON_ERROR_STOP=1 -c "select current_setting('server_version_num')::integer / 10000;"
    if ($LASTEXITCODE -ne 0 -or $serverMajor -notmatch '^\d+$') { throw 'Could not verify the remote PostgreSQL version.' }
    $dumpVersion = & $pgDump --version
    if ($dumpVersion -notmatch ' (\d+)\.' -or [int]$Matches[1] -lt [int]$serverMajor) {
        throw "Install pg_dump matching or newer than remote PostgreSQL $serverMajor."
    }
    $folder = Join-Path $root ('harmony-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Path $folder | Out-Null
    $archive = Join-Path $folder 'database.pgdump'
    $roles = Join-Path $folder 'roles.csv'
    $memberships = Join-Path $folder 'role-memberships.csv'
    $extensions = Join-Path $folder 'extensions.csv'
    $index = Join-Path $folder 'archive-index.txt'
    $dumpOptions = @('--format=custom', '--schema=public', '--schema=harmony_private', '--schema=auth',
        '--exclude-table-data=auth.sessions', '--exclude-table-data=auth.refresh_tokens',
        '--exclude-table-data=auth.one_time_tokens', '--exclude-table-data=auth.flow_state',
        '--exclude-table-data=auth.mfa_challenges', '--exclude-table-data=auth.mfa_amr_claims',
        '--exclude-table-data=auth.saml_relay_states',
        '--lock-wait-timeout=15s', '--file', $archive)
    & $pgDump @connection @dumpOptions
    if ($LASTEXITCODE -ne 0) { throw 'Dump failed. Treat the output directory as incomplete.' }

    $roleQuery = 'copy (select rolname,rolsuper,rolinherit,rolcreaterole,rolcreatedb,rolcanlogin,rolreplication,rolbypassrls,rolconnlimit,rolvaliduntil from pg_roles order by rolname) to stdout with csv header'
    $membershipQuery = "copy (select parent.rolname as role, member.rolname as member, grantor.rolname as grantor, m.admin_option, to_jsonb(m)->>'inherit_option' as inherit_option, to_jsonb(m)->>'set_option' as set_option from pg_auth_members m join pg_roles parent on parent.oid=m.roleid join pg_roles member on member.oid=m.member left join pg_roles grantor on grantor.oid=m.grantor order by 1,2,3) to stdout with csv header"
    & $psql @connection -X -q -v ON_ERROR_STOP=1 -o $roles -c $roleQuery
    if ($LASTEXITCODE -ne 0) { throw 'Role inventory failed. Treat the output directory as incomplete.' }
    & $psql @connection -X -q -v ON_ERROR_STOP=1 -o $memberships -c $membershipQuery
    if ($LASTEXITCODE -ne 0) { throw 'Role membership inventory failed. Treat the output directory as incomplete.' }
    & $psql @connection -X -q -v ON_ERROR_STOP=1 -o $extensions -c 'copy (select e.extname,e.extversion,n.nspname from pg_extension e join pg_namespace n on n.oid=e.extnamespace order by 1) to stdout with csv header'
    if ($LASTEXITCODE -ne 0) { throw 'Extension inventory failed. Treat the output directory as incomplete.' }

    & $pgRestore --list --file $index $archive
    if ($LASTEXITCODE -ne 0) { throw 'The archive index could not be read.' }
    & $pgRestore --file NUL $archive
    if ($LASTEXITCODE -ne 0) { throw 'The archive failed full read verification.' }
    $contents = Get-Content -LiteralPath $index -Raw
    foreach ($expected in @('TABLE DATA auth users ', 'TABLE DATA auth identities ', 'TABLE DATA public clients ',
        'TABLE DATA harmony_private admin_users ', 'TABLE DATA harmony_private schedule_templates ', 'POLICY public ', 'FUNCTION ')) {
        if (-not $contents.Contains($expected)) { throw "Missing archive entry: $expected" }
    }
    Get-FileHash -Algorithm SHA256 -LiteralPath @($archive, $roles, $memberships, $extensions, $index) |
        Select-Object @{ Name='File'; Expression={ Split-Path -Leaf $_.Path } }, Hash |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $folder 'sha256.json') -Encoding UTF8
    Write-Output "Verified archive and role inventory: $folder"
} finally {
    foreach ($name in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
    }
}
