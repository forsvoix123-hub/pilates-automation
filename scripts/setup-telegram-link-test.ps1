# Run once in an interactive PowerShell, before deploying Telegram linking.
param(
    [string]$RootCertificate = (Join-Path $env:USERPROFILE 'Downloads\prod-ca-2021 (1).crt'),
    [string]$Psql = (Join-Path $env:USERPROFILE 'PostgreSQL17\bin\psql.exe')
)

$ErrorActionPreference = 'Stop'
$project = 'harmony-family-telegram-test'
$scope = 'pilates19'
$id = 'prj_zDhVSuniHiTFVjhNfUOc1KH1k6pB'
$migration = Join-Path $PSScriptRoot '..\supabase\migrations\20261203001800_harmony_telegram_link.sql'
$certificate = (Resolve-Path -LiteralPath $RootCertificate).ProviderPath
$psqlPath = (Resolve-Path -LiteralPath $Psql).ProviderPath
$metadata = npx.cmd --yes vercel@latest api "/v9/projects/$project" --scope $scope --raw | Out-String | ConvertFrom-Json
if ($LASTEXITCODE -or $metadata.id -ne $id -or $metadata.link) { throw 'Unexpected Vercel target.' }

$database = 'host=aws-1-eu-west-2.pooler.supabase.com port=5432 dbname=postgres user=postgres.gcyjiyjyymljavvkyufs sslmode=verify-full connect_timeout=15'
$token = Read-Host 'Test Telegram bot token' -AsSecureString
$password = Read-Host 'Database password for harmony-family-test' -AsSecureString
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
$bytes = New-Object byte[] 32
$rng.GetBytes($bytes)
$signingKey = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
$botToken = [pscredential]::new('bot', $token).GetNetworkCredential().Password.Trim()
$previous = @{}
foreach ($name in 'PGPASSWORD', 'PGSSLROOTCERT', 'PGHOSTADDR', 'PGOPTIONS', 'HARMONY_TELEGRAM_SETUP_KEY') {
    $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

try {
    if ($botToken -cnotmatch '^\d+:[A-Za-z0-9_-]+$' -or !$password.Length) { throw 'Invalid or missing credential.' }
    try {
        $bot = Invoke-RestMethod -Uri "https://api.telegram.org/bot$botToken/getMe" -TimeoutSec 15
        if (!$bot.ok) { throw 'Telegram rejected the token.' }
    } catch { throw 'Could not validate the test bot token with Telegram.' }

    $env:PGPASSWORD = [pscredential]::new('db', $password).GetNetworkCredential().Password
    $env:PGSSLROOTCERT = $certificate
    Remove-Item Env:PGHOSTADDR, Env:PGOPTIONS -ErrorAction SilentlyContinue
    $probe = & $psqlPath -X -qAt -w -v ON_ERROR_STOP=1 -d $database -c @'
select case
  when current_database() <> 'postgres' or current_user <> 'postgres'
    or to_regprocedure('public.load_studio_snapshot(boolean)') is null then 'wrong_target'
  when to_regprocedure('public.link_studio_telegram(bigint,bigint,text,text)') is null
    and to_regclass('harmony_private.telegram_link_config') is null then 'pending'
  when to_regprocedure('public.link_studio_telegram(bigint,bigint,text,text)') is not null
    and to_regprocedure('public.unlink_studio_telegram()') is not null
    and to_regprocedure('public.list_studio_telegram_status(boolean)') is not null
    and to_regclass('harmony_private.telegram_link_config') is not null then 'applied'
  else 'unexpected_schema'
end;
'@
    if ($LASTEXITCODE -or $probe -notin 'pending', 'applied') { throw 'Test database preflight failed.' }
    if ($probe -eq 'pending') {
        & $psqlPath -X -q -w -v ON_ERROR_STOP=1 -d $database -f $migration
        if ($LASTEXITCODE) { throw 'Test migration failed.' }
    }

    $env:HARMONY_TELEGRAM_SETUP_KEY = $signingKey
    @'
\getenv proof_key HARMONY_TELEGRAM_SETUP_KEY
insert into harmony_private.telegram_link_config(signing_key) values (decode($1,'hex'))
on conflict (singleton) do update set signing_key=excluded.signing_key
\bind :proof_key
\g
'@ | & $psqlPath -X -q -w -v ON_ERROR_STOP=1 -d $database -f -
    if ($LASTEXITCODE) { throw 'Test signing key setup failed.' }
    Remove-Item Env:PGPASSWORD, Env:HARMONY_TELEGRAM_SETUP_KEY -ErrorAction SilentlyContinue

    foreach ($secret in @(
        @{ name = 'TELEGRAM_BOT_TOKEN'; value = $botToken },
        @{ name = 'HARMONY_TELEGRAM_LINK_SIGNING_KEY'; value = $signingKey }
    )) {
        $oldPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = $secret.value | npx.cmd --yes vercel@latest env add $secret.name --environment production --type secret --project $project --scope $scope --force --yes 2>&1
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldPreference }
        if ($code) { throw "Vercel could not save $($secret.name) for the test site." }
    }
    Write-Host 'TEST TELEGRAM SETUP OK. No deployment started.'
} finally {
    foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
    [Array]::Clear($bytes, 0, $bytes.Length)
    $rng.Dispose()
    $token.Dispose()
    $password.Dispose()
}
