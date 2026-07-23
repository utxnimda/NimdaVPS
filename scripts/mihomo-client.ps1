# Clash/Mihomo client bundle generation helpers.

Set-StrictMode -Version Latest

function Write-MihomoUtf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8)
}

function ConvertTo-MihomoYamlScalar {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value -match "[`r`n]") {
        throw 'A Mihomo YAML scalar cannot contain a newline.'
    }
    $escaped = $Value.Replace("'", "''")
    return "'$escaped'"
}

function Get-MihomoCertificateSha256Fingerprint {
    param([Parameter(Mandatory = $true)][string]$CertificatePath)

    if (-not (Test-Path -LiteralPath $CertificatePath -PathType Leaf)) {
        throw "Mihomo certificate does not exist: $CertificatePath"
    }

    $pem = [System.IO.File]::ReadAllText($CertificatePath)
    $match = [regex]::Match(
        $pem,
        '-----BEGIN CERTIFICATE-----(?<Body>.*?)-----END CERTIFICATE-----',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    if (-not $match.Success) {
        throw "Mihomo certificate is not valid PEM: $CertificatePath"
    }

    try {
        $der = [Convert]::FromBase64String(($match.Groups['Body'].Value -replace '\s', ''))
    } catch {
        throw "Mihomo certificate contains invalid Base64: $CertificatePath"
    }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash($der)
    } finally {
        $sha256.Dispose()
    }
    return (($hash | ForEach-Object { $_.ToString('X2') }) -join ':')
}

function New-MihomoClientBundle {
    param(
        [Parameter(Mandatory = $true)][string]$OutputDir,
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][string]$TlsName,
        [Parameter(Mandatory = $true)][string]$CertificatePath,
        [Parameter(Mandatory = $true)][string]$NodeName,
        [Parameter(Mandatory = $true)][int]$MixedPort,
        [Parameter(Mandatory = $true)][string]$ExpectedExitIp
    )

    if ([string]::IsNullOrWhiteSpace($Password)) { throw 'Mihomo AnyTLS password cannot be empty.' }
    if ([string]::IsNullOrWhiteSpace($NodeName)) { throw 'MIHOMO_NAME cannot be empty.' }
    if ($Port -lt 1 -or $Port -gt 65535) { throw "Invalid Mihomo server port: $Port" }
    if ($MixedPort -lt 1 -or $MixedPort -gt 65535) { throw "Invalid Mihomo mixed port: $MixedPort" }

    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    $node = ConvertTo-MihomoYamlScalar $NodeName
    $serverValue = ConvertTo-MihomoYamlScalar $Server
    $passwordValue = ConvertTo-MihomoYamlScalar $Password
    $tlsNameValue = ConvertTo-MihomoYamlScalar $TlsName
    $fingerprint = Get-MihomoCertificateSha256Fingerprint $CertificatePath
    $fingerprintValue = ConvertTo-MihomoYamlScalar $fingerprint

    $config = @"
# Generated locally by NimdaVPS. This file contains a sensitive proxy password.
mixed-port: $MixedPort
allow-lan: false
bind-address: '127.0.0.1'
mode: rule
log-level: info
ipv6: false
unified-delay: true
tcp-concurrent: true
find-process-mode: strict
geodata-mode: false
geo-auto-update: true
geo-update-interval: 24
geox-url:
  mmdb: 'https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb'

profile:
  store-selected: true
  store-fake-ip: true

tun:
  enable: false
  stack: mixed
  auto-route: true
  auto-redirect: true
  auto-detect-interface: true
  dns-hijack:
    - 'any:53'

dns:
  enable: true
  listen: '127.0.0.1:1053'
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: '198.18.0.1/16'
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  nameserver:
    - 'https://dns.alidns.com/dns-query'
    - 'https://doh.pub/dns-query'
  proxy-server-nameserver:
    - 'https://dns.alidns.com/dns-query'
    - 'https://doh.pub/dns-query'
  fake-ip-filter:
    - '*.lan'
    - '*.local'
    - 'localhost.ptlogin2.qq.com'
    - 'time.*.com'

proxies:
  - name: $node
    type: anytls
    server: $serverValue
    port: $Port
    password: $passwordValue
    sni: $tlsNameValue
    client-fingerprint: chrome
    fingerprint: $fingerprintValue
    udp: true
    skip-cert-verify: true
    idle-session-check-interval: 30
    idle-session-timeout: 30
    min-idle-session: 0

proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - $node
      - DIRECT
  - name: DEFAULT
    type: select
    proxies:
      - DIRECT
      - PROXY
  - name: GLOBAL
    type: select
    proxies:
      - PROXY
      - DEFAULT
      - $node
      - DIRECT

rules:
  # Put custom PROCESS-NAME/DOMAIN rules above the private-network rules.
  - 'PROCESS-NAME,Codex.exe,PROXY'
  - 'DOMAIN,api.ipify.org,PROXY'
  - 'DOMAIN-SUFFIX,openai.com,PROXY'
  - 'DOMAIN-SUFFIX,chatgpt.com,PROXY'
  - 'DOMAIN-SUFFIX,oaistatic.com,PROXY'
  - 'DOMAIN-SUFFIX,oaiusercontent.com,PROXY'
  - 'DOMAIN-SUFFIX,github.com,PROXY'
  - 'DOMAIN-SUFFIX,githubusercontent.com,PROXY'
  - 'DOMAIN-SUFFIX,google.com,PROXY'
  - 'DOMAIN-SUFFIX,googleapis.com,PROXY'
  - 'DOMAIN-SUFFIX,gstatic.com,PROXY'
  - 'DOMAIN-SUFFIX,youtube.com,PROXY'
  - 'DOMAIN-SUFFIX,ytimg.com,PROXY'
  - 'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve'
  - 'IP-CIDR,100.64.0.0/10,DIRECT,no-resolve'
  - 'IP-CIDR,127.0.0.0/8,DIRECT,no-resolve'
  - 'IP-CIDR,169.254.0.0/16,DIRECT,no-resolve'
  - 'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve'
  - 'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve'
  - 'GEOIP,CN,DIRECT,no-resolve'
  - 'MATCH,DEFAULT'
"@
    $configPath = Join-Path $OutputDir 'config.yaml'
    Write-MihomoUtf8NoBom $configPath ($config.TrimStart() + "`n")

    $readme = @(
        '# NimdaVPS Clash/Mihomo client',
        '',
        'Import config.yaml as a local profile in a client that uses the Mihomo/Clash Meta core. The legacy Clash Premium core does not support AnyTLS.',
        '',
        'The default mode is Rule:',
        '',
        '- PROXY selects NimdaVPS by default. Select DIRECT to disable explicit proxy rules temporarily.',
        '- DEFAULT selects DIRECT by default, so only processes and domains near the top of rules use the proxy. Select PROXY to proxy other unmatched traffic.',
        '- To proxy everything captured by the client, switch to Global mode and select NimdaVPS in GLOBAL.',
        '- System proxy mode captures applications that honor the Windows HTTP proxy. Enable TUN to apply process rules and capture most other applications.',
        '',
        'For custom routing, add PROCESS-NAME, DOMAIN, or DOMAIN-SUFFIX rules near the top of config.yaml. Rules are matched from top to bottom.',
        '',
        "Local HTTP/SOCKS5 mixed port: 127.0.0.1:$MixedPort.",
        "Expected public exit through XJP: $ExpectedExitIp.",
        '',
        'This profile contains the AnyTLS password and certificate fingerprint. Do not upload it to a public subscription, cloud drive, or group chat.'
    ) -join "`n"
    Write-MihomoUtf8NoBom (Join-Path $OutputDir 'README.md') ($readme + "`n")

    return [ordered]@{
        Directory = $OutputDir
        Config = $configPath
        Fingerprint = $fingerprint
    }
}
