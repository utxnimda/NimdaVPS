[CmdletBinding()]
param(
    [string]$ConfigFile = 'config\deploy.env',
    [string]$SecretsFile = 'state\secrets.env',
    [string]$OutputDir = 'state\mihomo'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
. (Join-Path $projectRoot 'scripts\mihomo-client.ps1')

function Resolve-ProjectPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return Join-Path $projectRoot $Path
}

function Read-MihomoEnvFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Configuration file does not exist: $Path"
    }
    $values = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        $separator = $trimmed.IndexOf('=')
        if ($separator -lt 1) { continue }
        $name = $trimmed.Substring(0, $separator).Trim()
        $value = $trimmed.Substring($separator + 1).Trim()
        $values[$name] = $value
    }
    return $values
}

function Get-MihomoRequiredValue {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Values,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if (-not $Values.ContainsKey($Name) -or [string]::IsNullOrWhiteSpace($Values[$Name])) {
        throw "Missing required setting: $Name"
    }
    return [string]$Values[$Name]
}

$configPath = Resolve-ProjectPath $ConfigFile
$secretsPath = Resolve-ProjectPath $SecretsFile
$resolvedOutputDir = Resolve-ProjectPath $OutputDir
$settings = Read-MihomoEnvFile $configPath
$secrets = Read-MihomoEnvFile $secretsPath
$nodeName = if ($settings.ContainsKey('MIHOMO_NAME') -and $settings['MIHOMO_NAME']) {
    [string]$settings['MIHOMO_NAME']
} else {
    'NimdaVPS'
}
$xjpDirectValue = if ($settings.ContainsKey('MIHOMO_XJP_DIRECT_ENABLED') -and $settings['MIHOMO_XJP_DIRECT_ENABLED']) {
    ([string]$settings['MIHOMO_XJP_DIRECT_ENABLED']).ToLowerInvariant()
} else {
    'false'
}
if ($xjpDirectValue -notin @('true', 'false')) {
    throw 'MIHOMO_XJP_DIRECT_ENABLED must be true or false.'
}
$xjpDirectEnabled = $xjpDirectValue -eq 'true'

$bundle = New-MihomoClientBundle `
    -OutputDir $resolvedOutputDir `
    -Server (Get-MihomoRequiredValue $settings 'HK_PUBLIC_IP') `
    -Port ([int](Get-MihomoRequiredValue $settings 'HK_PORT')) `
    -Password (Get-MihomoRequiredValue $secrets 'CLIENT_PASSWORD') `
    -TlsName (Get-MihomoRequiredValue $settings 'HK_TLS_NAME') `
    -CertificatePath (Join-Path $projectRoot 'state\certs\hk-ca.pem') `
    -NodeName $nodeName `
    -MixedPort ([int](Get-MihomoRequiredValue $settings 'LOCAL_PROXY_PORT')) `
    -ExpectedExitIp (Get-MihomoRequiredValue $settings 'XJP_PUBLIC_IP') `
    -XjpDirectEnabled $xjpDirectEnabled `
    -XjpServer (Get-MihomoRequiredValue $settings 'XJP_PUBLIC_IP') `
    -XjpPort ([int](Get-MihomoRequiredValue $settings 'XJP_PORT')) `
    -XjpPassword (Get-MihomoRequiredValue $secrets 'BACKHAUL_PASSWORD') `
    -XjpTlsName (Get-MihomoRequiredValue $settings 'XJP_TLS_NAME') `
    -XjpCertificatePath (Join-Path $projectRoot 'state\certs\xjp-ca.pem')

Write-Host "Clash/Mihomo configuration generated: $($bundle.Config)"
