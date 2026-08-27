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
        [Parameter(Mandatory = $true)][string]$ExpectedExitIp,
        [bool]$XjpDirectEnabled = $false,
        [string]$XjpServer = '',
        [int]$XjpPort = 0,
        [string]$XjpPassword = '',
        [string]$XjpTlsName = '',
        [string]$XjpCertificatePath = ''
    )

    if ([string]::IsNullOrWhiteSpace($Password)) { throw 'Mihomo AnyTLS password cannot be empty.' }
    if ([string]::IsNullOrWhiteSpace($NodeName)) { throw 'MIHOMO_NAME cannot be empty.' }
    if ($Port -lt 1 -or $Port -gt 65535) { throw "Invalid Mihomo server port: $Port" }
    if ($MixedPort -lt 1 -or $MixedPort -gt 65535) { throw "Invalid Mihomo mixed port: $MixedPort" }
    if ($XjpDirectEnabled) {
        if ([string]::IsNullOrWhiteSpace($XjpServer)) { throw 'XJP direct server cannot be empty.' }
        if ($XjpPort -lt 1 -or $XjpPort -gt 65535) { throw "Invalid XJP direct port: $XjpPort" }
        if ([string]::IsNullOrWhiteSpace($XjpPassword)) { throw 'XJP direct AnyTLS password cannot be empty.' }
        if ([string]::IsNullOrWhiteSpace($XjpTlsName)) { throw 'XJP direct TLS name cannot be empty.' }
        if ([string]::IsNullOrWhiteSpace($XjpCertificatePath)) { throw 'XJP direct certificate path cannot be empty.' }
    }

    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    $hkNodeName = if ($XjpDirectEnabled) { "$NodeName-HK-Chain" } else { $NodeName }
    $hkNode = ConvertTo-MihomoYamlScalar $hkNodeName
    $serverValue = ConvertTo-MihomoYamlScalar $Server
    $passwordValue = ConvertTo-MihomoYamlScalar $Password
    $tlsNameValue = ConvertTo-MihomoYamlScalar $TlsName
    $hkFingerprint = Get-MihomoCertificateSha256Fingerprint $CertificatePath
    $fingerprintValue = ConvertTo-MihomoYamlScalar $hkFingerprint

    $proxiesYaml = @"
  - name: $hkNode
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
"@
    $proxyGroupsYaml = @"
  - name: PROXY
    type: select
    proxies:
      - $hkNode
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
      - $hkNode
      - DIRECT
"@
    $xjpFingerprint = ''
    $routingSummary = @(
        "- PROXY is pinned to $NodeName, so explicit proxy rules cannot accidentally fall back to DIRECT.",
        '- DEFAULT selects DIRECT by default, so only processes and domains near the top of rules use the proxy. Select PROXY to proxy other unmatched traffic.',
        '- Codex process names use PROXY through a PROCESS-NAME-WILDCARD rule.'
    )

    if ($XjpDirectEnabled) {
        $xjpNode = ConvertTo-MihomoYamlScalar "$NodeName-XJP-Direct"
        $autoNode = ConvertTo-MihomoYamlScalar "$NodeName-AUTO"
        $xjpServerValue = ConvertTo-MihomoYamlScalar $XjpServer
        $xjpPasswordValue = ConvertTo-MihomoYamlScalar $XjpPassword
        $xjpTlsNameValue = ConvertTo-MihomoYamlScalar $XjpTlsName
        $xjpFingerprint = Get-MihomoCertificateSha256Fingerprint $XjpCertificatePath
        $xjpFingerprintValue = ConvertTo-MihomoYamlScalar $xjpFingerprint
        $proxiesYaml = @"
  - name: $xjpNode
    type: anytls
    server: $xjpServerValue
    port: $XjpPort
    password: $xjpPasswordValue
    sni: $xjpTlsNameValue
    client-fingerprint: chrome
    fingerprint: $xjpFingerprintValue
    udp: true
    skip-cert-verify: true
    idle-session-check-interval: 30
    idle-session-timeout: 30
    min-idle-session: 0
  - name: $hkNode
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
"@
        $proxyGroupsYaml = @"
  - name: $autoNode
    type: fallback
    proxies:
      - $xjpNode
      - $hkNode
    url: 'https://www.gstatic.com/generate_204'
    interval: 20
    lazy: false
    timeout: 1500
    max-failed-times: 1
    expected-status: 204
  - name: PROXY
    type: select
    proxies:
      - $autoNode
      - $xjpNode
      - $hkNode
  - name: DEFAULT
    type: select
    proxies:
      - DIRECT
      - PROXY
  - name: GLOBAL
    type: select
    proxies:
      - PROXY
      - $autoNode
      - DEFAULT
      - $xjpNode
      - $hkNode
      - DIRECT
"@
        $routingSummary = @(
            "- PROXY selects $NodeName-AUTO by default. AUTO checks real HTTPS availability every 20 seconds, preferring XJP direct and falling back to HK -> XJP after a failed 1.5-second check.",
            '- In Clash Verge, PROXY can also force XJP direct or HK double-hop for troubleshooting.',
            '- DEFAULT selects DIRECT by default, so only processes and domains near the top of rules use PROXY. Select PROXY to proxy other unmatched traffic.',
            '- Codex process names use PROXY through a PROCESS-NAME-WILDCARD rule.'
        )
    }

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
$proxiesYaml

proxy-groups:
$proxyGroupsYaml

rules:
  # Codex follows PROXY (including XJP -> HK automatic failover) even when DEFAULT is DIRECT.
  - 'PROCESS-NAME-WILDCARD,*codex*,PROXY'

  # Core services that must use the proxy.
  - 'DOMAIN,api.ipify.org,PROXY'
  - 'DOMAIN-SUFFIX,sexinsex.net,PROXY'
  - 'DOMAIN-SUFFIX,services.googleapis.cn,PROXY'
  - 'DOMAIN-SUFFIX,xn--ngstr-lra8j.com,PROXY'
  - 'DOMAIN-SUFFIX,openai.com,PROXY'
  - 'DOMAIN-SUFFIX,chatgpt.com,PROXY'
  - 'DOMAIN-SUFFIX,oaistatic.com,PROXY'
  - 'DOMAIN-SUFFIX,oaiusercontent.com,PROXY'
  - 'DOMAIN-SUFFIX,github.com,PROXY'
  - 'DOMAIN-SUFFIX,githubusercontent.com,PROXY'
  - 'DOMAIN-SUFFIX,google.com,PROXY'
  - 'DOMAIN-SUFFIX,googleapis.com,PROXY'
  - 'DOMAIN-SUFFIX,googleusercontent.com,PROXY'
  - 'DOMAIN-SUFFIX,googlevideo.com,PROXY'
  - 'DOMAIN-SUFFIX,gstatic.com,PROXY'
  - 'DOMAIN-SUFFIX,ggpht.com,PROXY'
  - 'DOMAIN-SUFFIX,gvt0.com,PROXY'
  - 'DOMAIN-SUFFIX,gvt1.com,PROXY'
  - 'DOMAIN-SUFFIX,youtube.com,PROXY'
  - 'DOMAIN-SUFFIX,ytimg.com,PROXY'
  - 'DOMAIN-KEYWORD,gmail,PROXY'
  - 'DOMAIN-KEYWORD,facebook,PROXY'
  - 'DOMAIN-SUFFIX,fb.me,PROXY'
  - 'DOMAIN-SUFFIX,fbcdn.net,PROXY'
  - 'DOMAIN-KEYWORD,twitter,PROXY'
  - 'DOMAIN-SUFFIX,twimg.com,PROXY'
  - 'DOMAIN-KEYWORD,instagram,PROXY'
  - 'DOMAIN-KEYWORD,dropbox,PROXY'
  - 'DOMAIN-KEYWORD,blogspot,PROXY'
  - 'DOMAIN-KEYWORD,whatsapp,PROXY'
  - 'DOMAIN-SUFFIX,telegram.org,PROXY'
  - 'DOMAIN-SUFFIX,telegra.ph,PROXY'
  - 'DOMAIN-SUFFIX,wikipedia.org,PROXY'
  - 'DOMAIN-SUFFIX,wikimedia.org,PROXY'
  - 'DOMAIN-SUFFIX,medium.com,PROXY'
  - 'DOMAIN-SUFFIX,docker.com,PROXY'

  # Useful reject rules imported from the current Biuuu profile.
  - 'DOMAIN-KEYWORD,adservice,REJECT'
  - 'DOMAIN-KEYWORD,adwords,REJECT'
  - 'DOMAIN-SUFFIX,doubleclick.net,REJECT'
  - 'DOMAIN-SUFFIX,appsflyer.com,REJECT'
  - 'DOMAIN-KEYWORD,mopub,REJECT'
  - 'DOMAIN-KEYWORD,umeng,REJECT'
  - 'DOMAIN-SUFFIX,vungle.com,REJECT'

  # Common mainland services imported from Biuuu stay direct.
  - 'DOMAIN-KEYWORD,alicdn,DIRECT'
  - 'DOMAIN-KEYWORD,alipay,DIRECT'
  - 'DOMAIN-KEYWORD,taobao,DIRECT'
  - 'DOMAIN-KEYWORD,baidu,DIRECT'
  - 'DOMAIN-SUFFIX,163.com,DIRECT'
  - 'DOMAIN-SUFFIX,bilibili.com,DIRECT'
  - 'DOMAIN-SUFFIX,bilivideo.com,DIRECT'
  - 'DOMAIN-SUFFIX,csdn.net,DIRECT'
  - 'DOMAIN-SUFFIX,douban.com,DIRECT'
  - 'DOMAIN-SUFFIX,doubanio.com,DIRECT'
  - 'DOMAIN-SUFFIX,iqiyi.com,DIRECT'
  - 'DOMAIN-SUFFIX,jd.com,DIRECT'
  - 'DOMAIN-SUFFIX,meituan.com,DIRECT'
  - 'DOMAIN-SUFFIX,meituan.net,DIRECT'
  - 'DOMAIN-SUFFIX,qcloud.com,DIRECT'
  - 'DOMAIN-SUFFIX,qq.com,DIRECT'
  - 'DOMAIN-SUFFIX,taobao.com,DIRECT'
  - 'DOMAIN-SUFFIX,tencent.com,DIRECT'
  - 'DOMAIN-SUFFIX,tmall.com,DIRECT'
  - 'DOMAIN-SUFFIX,weibo.com,DIRECT'
  - 'DOMAIN-SUFFIX,youku.com,DIRECT'
  - 'DOMAIN-SUFFIX,zhihu.com,DIRECT'
  - 'DOMAIN-SUFFIX,zhimg.com,DIRECT'

  # Private networks and remaining mainland traffic stay direct.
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

    $readmeLines = @(
        '# NimdaVPS Clash/Mihomo client',
        '',
        'Import config.yaml as a local profile in a client that uses the Mihomo/Clash Meta core. The legacy Clash Premium core does not support AnyTLS.',
        '',
        'The default mode is Rule:',
        ''
    )
    $readmeLines += $routingSummary
    $readmeLines += @(
        '- To proxy everything captured by the client, switch to Global mode and select NimdaVPS in GLOBAL.',
        '- System proxy mode captures applications that honor the Windows HTTP proxy. Enable TUN to apply process rules and capture most other applications.',
        '',
        'For custom routing, add PROCESS-NAME, DOMAIN, or DOMAIN-SUFFIX rules near the top of config.yaml. Rules are matched from top to bottom.',
        '',
        "Local HTTP/SOCKS5 mixed port: 127.0.0.1:$MixedPort.",
        "Expected public exit through XJP: $ExpectedExitIp.",
        '',
        'This profile contains the AnyTLS password and certificate fingerprint. Do not upload it to a public subscription, cloud drive, or group chat.'
    )
    $readme = $readmeLines -join "`n"
    Write-MihomoUtf8NoBom (Join-Path $OutputDir 'README.md') ($readme + "`n")

    return [ordered]@{
        Directory = $OutputDir
        Config = $configPath
        Fingerprint = $hkFingerprint
        HkFingerprint = $hkFingerprint
        XjpFingerprint = $xjpFingerprint
    }
}
