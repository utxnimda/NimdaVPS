[CmdletBinding()]
param(
    [string]$ConfigFile = "config\deploy.env"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$state = Join-Path $root "state"
$knownHosts = Join-Path $state "known_hosts"
$configPath = if ([IO.Path]::IsPathRooted($ConfigFile)) { $ConfigFile } else { Join-Path $root $ConfigFile }

if (-not (Test-Path -LiteralPath $configPath)) {
    throw "Config file not found: $configPath"
}

$settings = @{}
foreach ($rawLine in Get-Content -LiteralPath $configPath) {
    $line = $rawLine.Trim()
    if (-not $line -or $line.StartsWith('#')) { continue }
    $index = $line.IndexOf('=')
    if ($index -lt 1) { continue }
    $settings[$line.Substring(0, $index).Trim()] = $line.Substring($index + 1).Trim()
}

function Require-Setting([string]$Name) {
    if (-not $settings.ContainsKey($Name) -or -not $settings[$Name]) { throw "Missing setting: $Name" }
    return [Environment]::ExpandEnvironmentVariables([string]$settings[$Name])
}

$nodes = @(
    @{
        Name = 'HK'
        Target = "$(Require-Setting 'HK_SSH_USER')@$(Require-Setting 'HK_PUBLIC_IP')"
        Key = Require-Setting 'HK_SSH_KEY'
        Command = "systemctl is-active nimdavps; systemctl is-active nimdavps-backhaul 2>/dev/null || true; ss -lntp | grep -E ':($(Require-Setting 'HK_PORT')|18443)[[:space:]]' || true"
    },
    @{
        Name = 'XJP'
        Target = "$(Require-Setting 'XJP_SSH_USER')@$(Require-Setting 'XJP_PUBLIC_IP')"
        Key = Require-Setting 'XJP_SSH_KEY'
        Command = "systemctl is-active nimdavps; ss -lntp | grep -E ':$(Require-Setting 'XJP_PORT')[[:space:]]' || true"
    }
)

foreach ($node in $nodes) {
    Write-Host "`n[$($node.Name)] $($node.Target)" -ForegroundColor Cyan
    $sshArgs = @(
        '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
        '-o', 'StrictHostKeyChecking=yes', '-o', "UserKnownHostsFile=$knownHosts",
        '-i', $node.Key, $node.Target, $node.Command
    )
    & ssh @sshArgs
    if ($LASTEXITCODE -ne 0) { throw "$($node.Name) status check failed" }
}

$clientDir = Join-Path $state 'client'
if (Test-Path -LiteralPath $clientDir) {
    Write-Host "`nClient: $clientDir" -ForegroundColor Green
    Write-Host "HTTP/SOCKS5: 127.0.0.1:$(Require-Setting 'LOCAL_PROXY_PORT')"
}
