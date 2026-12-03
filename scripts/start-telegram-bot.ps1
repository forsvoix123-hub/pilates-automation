param(
    [Parameter(Mandatory)]
    [string]$MiniAppUrl
)

$ErrorActionPreference = 'Stop'
$token = Read-Host 'Test bot token from BotFather' -AsSecureString
$previousToken = $env:TELEGRAM_BOT_TOKEN
$previousUrl = $env:TELEGRAM_MINI_APP_URL
Push-Location -LiteralPath (Join-Path $PSScriptRoot '..')
try {
    $env:TELEGRAM_BOT_TOKEN = [pscredential]::new('bot', $token).GetNetworkCredential().Password
    $env:TELEGRAM_MINI_APP_URL = $MiniAppUrl
    npm.cmd run bot:poll
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    $env:TELEGRAM_BOT_TOKEN = $previousToken
    $env:TELEGRAM_MINI_APP_URL = $previousUrl
    $token.Dispose()
    Pop-Location
}
