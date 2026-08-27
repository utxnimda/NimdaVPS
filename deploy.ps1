[CmdletBinding()]
param(
    [string]$ConfigFile = "config\deploy.env",
    [switch]$SkipClient,
    [switch]$SkipEndToEndTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$StateDir = Join-Path $ProjectRoot "state"
$KnownHosts = Join-Path $StateDir "known_hosts"
$Installer = Join-Path $ProjectRoot "scripts\install-node.sh"
$BackhaulInstaller = Join-Path $ProjectRoot "scripts\install-ssh-backhaul.sh"
$ShadowrocketGenerator = Join-Path $ProjectRoot "scripts\shadowrocket-client.ps1"
$MihomoGenerator = Join-Path $ProjectRoot "scripts\mihomo-client.ps1"

foreach ($generator in $ShadowrocketGenerator, $MihomoGenerator) {
    if (-not (Test-Path -LiteralPath $generator -PathType Leaf)) {
        throw "缺少安装脚本：$generator"
    }
}
. $ShadowrocketGenerator
. $MihomoGenerator

function Write-Step {
    param([string]$Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Write-Utf8NoBom {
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

function Read-EnvFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "配置文件不存在：$Path。请先复制 config\example.env 为 config\deploy.env。"
    }

    $result = @{}
    foreach ($rawLine in Get-Content -LiteralPath $Path) {
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }
        $separator = $line.IndexOf("=")
        if ($separator -lt 1) { throw "配置行格式错误：$rawLine" }
        $name = $line.Substring(0, $separator).Trim()
        $value = $line.Substring($separator + 1).Trim()
        if (($value.StartsWith('"') -and $value.EndsWith('"')) -or
            ($value.StartsWith("'") -and $value.EndsWith("'"))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $result[$name] = $value
    }
    return $result
}

function Get-RequiredSetting {
    param(
        [hashtable]$Settings,
        [string]$Name
    )
    if (-not $Settings.ContainsKey($Name) -or [string]::IsNullOrWhiteSpace($Settings[$Name])) {
        throw "缺少配置项：$Name"
    }
    return [string]$Settings[$Name]
}

function Get-Setting {
    param(
        [hashtable]$Settings,
        [string]$Name,
        [string]$Default
    )
    if ($Settings.ContainsKey($Name) -and -not [string]::IsNullOrWhiteSpace($Settings[$Name])) {
        return [string]$Settings[$Name]
    }
    return $Default
}

function Assert-IPv4 {
    param([string]$Name, [string]$Value)
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($Value, [ref]$parsed) -or
        $parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "$Name 不是有效的 IPv4 地址：$Value"
    }
}

function Assert-Port {
    param([string]$Name, [string]$Value)
    $port = 0
    if (-not [int]::TryParse($Value, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw "$Name 不是有效端口：$Value"
    }
}

function Assert-TlsName {
    param([string]$Name, [string]$Value)
    if ($Value -notmatch '^[A-Za-z0-9.-]+$') {
        throw "$Name 只能包含字母、数字、点和连字符：$Value"
    }
}

function Assert-CidrList {
    param([string]$Name, [string]$Value)
    foreach ($cidr in $Value.Split(',')) {
        if ($cidr -notmatch '^([^/]+)/([0-9]{1,2})$') { throw "$Name 包含无效 CIDR：$cidr" }
        Assert-IPv4 $Name $Matches[1]
        if ([int]$Matches[2] -gt 32) { throw "$Name 包含无效 CIDR：$cidr" }
    }
}

function Resolve-LocalFile {
    param([string]$Name, [string]$Path)
    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    if (-not [System.IO.Path]::IsPathRooted($expanded)) {
        $expanded = Join-Path $ProjectRoot $expanded
    }
    $resolved = [System.IO.Path]::GetFullPath($expanded)
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "$Name 文件不存在：$resolved"
    }
    return $resolved
}

function New-RandomSecret {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return [Convert]::ToBase64String($bytes)
}

function Get-SshArgs {
    param([hashtable]$Node)
    return @(
        '-o', 'BatchMode=yes',
        '-o', 'ConnectTimeout=10',
        '-o', 'ServerAliveInterval=15',
        '-o', 'ServerAliveCountMax=3',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=$KnownHosts",
        '-i', $Node.Key
    )
}

function Invoke-Ssh {
    param(
        [hashtable]$Node,
        [string]$RemoteCommand
    )
    $args = Get-SshArgs $Node
    & ssh @args $Node.Target $RemoteCommand | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "SSH 命令失败：$($Node.Name)（退出码 $LASTEXITCODE）"
    }
}

function Invoke-SshCapture {
    param(
        [hashtable]$Node,
        [string]$RemoteCommand
    )
    $args = Get-SshArgs $Node
    $output = & ssh @args $Node.Target $RemoteCommand
    if ($LASTEXITCODE -ne 0) {
        throw "SSH 命令失败：$($Node.Name)（退出码 $LASTEXITCODE）"
    }
    return ($output -join "`n")
}

function Test-RemoteTcp {
    param(
        [hashtable]$Node,
        [string]$HostName,
        [int]$Port
    )
    $args = Get-SshArgs $Node
    $command = "timeout 4 bash -c '</dev/tcp/$HostName/$Port'"
    & ssh @args $Node.Target $command *> $null
    return ($LASTEXITCODE -eq 0)
}

function Copy-ToNode {
    param(
        [hashtable]$Node,
        [string]$LocalPath,
        [string]$RemotePath
    )
    $args = Get-SshArgs $Node
    & scp @args $LocalPath "$($Node.Target):$RemotePath"
    if ($LASTEXITCODE -ne 0) {
        throw "上传失败：$LocalPath -> $($Node.Name):$RemotePath"
    }
}

function Copy-FromNode {
    param(
        [hashtable]$Node,
        [string]$RemotePath,
        [string]$LocalPath
    )
    $parent = Split-Path -Parent $LocalPath
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $args = Get-SshArgs $Node
    & scp @args "$($Node.Target):$RemotePath" $LocalPath
    if ($LASTEXITCODE -ne 0) {
        throw "下载失败：$($Node.Name):$RemotePath -> $LocalPath"
    }
}

function Test-LocalTcp {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 5000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        if (-not $task.Wait($TimeoutMs)) { return $false }
        return $client.Connected
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Write-NodeEnv {
    param(
        [string]$Path,
        $Values
    )
    $lines = foreach ($entry in $Values.GetEnumerator()) {
        "$($entry.Key)=$($entry.Value)"
    }
    Write-Utf8NoBom $Path (($lines -join "`n") + "`n")
}

function Install-Node {
    param(
        [hashtable]$Node,
        [string]$EnvPath,
        [string]$UpstreamCertificate = ""
    )
    $remoteInstaller = "/tmp/nimdavps-install-node.sh"
    $remoteEnv = "/tmp/nimdavps-node.env"
    Copy-ToNode $Node $Installer $remoteInstaller
    Copy-ToNode $Node $EnvPath $remoteEnv
    if ($UpstreamCertificate) {
        Copy-ToNode $Node $UpstreamCertificate "/tmp/nimdavps-upstream-ca.pem"
    }
    Invoke-Ssh $Node "chmod 0700 $remoteInstaller $remoteEnv && $remoteInstaller $remoteEnv"
}

function Prepare-SshBackhaul {
    param(
        [hashtable]$HkNode,
        [hashtable]$XjpNode,
        [hashtable]$Settings,
        [string]$RemoteState
    )
    if (-not (Test-RemoteTcp $HkNode (Get-RequiredSetting $Settings 'XJP_PUBLIC_IP') 22)) {
        throw "HK 无法连接 XJP 的 SSH/22，不能建立 TCP 回程隧道。请允许 HK 公网 IP 访问 XJP TCP/22。"
    }

    $publicKey = Invoke-SshCapture $HkNode "install -d -o root -g root -m 0700 /etc/nimdavps && test -s /etc/nimdavps/backhaul_ed25519 || ssh-keygen -q -t ed25519 -N '' -C nimdavps-backhaul -f /etc/nimdavps/backhaul_ed25519; cat /etc/nimdavps/backhaul_ed25519.pub"
    $keyLine = ($publicKey -split "`n" | Where-Object { $_ -match '^ssh-ed25519 [A-Za-z0-9+/=]+' } | Select-Object -Last 1).Trim()
    if ($keyLine -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+(?:\s+.*)?$') {
        throw "HK 生成的 SSH 回程公钥格式无效"
    }
    $publicKeyPath = Join-Path $RemoteState 'backhaul.pub'
    Write-Utf8NoBom $publicKeyPath ($keyLine + "`n")
    $authorizeEnv = Join-Path $RemoteState 'backhaul-authorize.env'
    Write-NodeEnv $authorizeEnv ([ordered]@{
        ROLE = 'authorize-xjp'
        PUBLIC_KEY_TEMP = '/tmp/nimdavps-backhaul.pub'
        REMOTE_PORT = Get-RequiredSetting $Settings 'XJP_PORT'
        KEY_LABEL = 'nimdavps-backhaul'
    })

    Copy-ToNode $XjpNode $BackhaulInstaller '/tmp/nimdavps-install-backhaul.sh'
    Copy-ToNode $XjpNode $publicKeyPath '/tmp/nimdavps-backhaul.pub'
    Copy-ToNode $XjpNode $authorizeEnv '/tmp/nimdavps-backhaul.env'
    Invoke-Ssh $XjpNode 'chmod 0700 /tmp/nimdavps-install-backhaul.sh /tmp/nimdavps-backhaul.env && /tmp/nimdavps-install-backhaul.sh /tmp/nimdavps-backhaul.env'
}

function Prepare-ClientSshEntry {
    param(
        [hashtable]$HkNode,
        [hashtable]$Settings,
        [string]$RemoteState
    )
    if (-not (Test-LocalTcp (Get-RequiredSetting $Settings 'HK_PUBLIC_IP') 22 5000)) {
        throw "本机既无法连接 HK 业务端口，也无法连接 HK SSH/22。请检查 HK 云安全组。"
    }
    if (-not (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) {
        throw "找不到 ssh-keygen，无法生成受限客户端隧道密钥。"
    }

    $entryDir = Join-Path $StateDir 'entry-tunnel'
    New-Item -ItemType Directory -Path $entryDir -Force | Out-Null
    $privateKey = Join-Path $entryDir 'entry_ed25519'
    $publicKey = "$privateKey.pub"
    if (-not (Test-Path -LiteralPath $privateKey) -or -not (Test-Path -LiteralPath $publicKey)) {
        & ssh-keygen -q -t ed25519 -N '""' -C 'nimdavps-entry' -f $privateKey
        if ($LASTEXITCODE -ne 0) { throw "生成客户端 SSH 隧道密钥失败" }
    }

    $authorizeEnv = Join-Path $RemoteState 'entry-authorize.env'
    Write-NodeEnv $authorizeEnv ([ordered]@{
        ROLE = 'authorize-hk'
        PUBLIC_KEY_TEMP = '/tmp/nimdavps-entry.pub'
        REMOTE_PORT = Get-RequiredSetting $Settings 'HK_PORT'
        KEY_LABEL = 'nimdavps-entry'
    })
    Copy-ToNode $HkNode $BackhaulInstaller '/tmp/nimdavps-install-backhaul.sh'
    Copy-ToNode $HkNode $publicKey '/tmp/nimdavps-entry.pub'
    Copy-ToNode $HkNode $authorizeEnv '/tmp/nimdavps-entry.env'
    Invoke-Ssh $HkNode 'chmod 0700 /tmp/nimdavps-install-backhaul.sh /tmp/nimdavps-entry.env && /tmp/nimdavps-install-backhaul.sh /tmp/nimdavps-entry.env'
    return $privateKey
}

function Enable-SshBackhaul {
    param(
        [hashtable]$HkNode,
        [hashtable]$Settings,
        [string]$RemoteState,
        [int]$LocalPort
    )
    $configureEnv = Join-Path $RemoteState 'backhaul-configure.env'
    Write-NodeEnv $configureEnv ([ordered]@{
        ROLE = 'configure-hk'
        XJP_HOST = Get-RequiredSetting $Settings 'XJP_PUBLIC_IP'
        REMOTE_PORT = Get-RequiredSetting $Settings 'XJP_PORT'
        LOCAL_PORT = $LocalPort
        KNOWN_HOSTS_TEMP = '/tmp/nimdavps-xjp-known-hosts'
    })
    Copy-ToNode $HkNode $BackhaulInstaller '/tmp/nimdavps-install-backhaul.sh'
    Copy-ToNode $HkNode $KnownHosts '/tmp/nimdavps-xjp-known-hosts'
    Copy-ToNode $HkNode $configureEnv '/tmp/nimdavps-backhaul.env'
    Invoke-Ssh $HkNode 'chmod 0700 /tmp/nimdavps-install-backhaul.sh /tmp/nimdavps-backhaul.env && /tmp/nimdavps-install-backhaul.sh /tmp/nimdavps-backhaul.env'
    if (-not (Test-RemoteTcp $HkNode '127.0.0.1' $LocalPort)) {
        throw "SSH 回程服务已启动，但 HK 本地转发端口不可达"
    }
}

function Write-JsonFile {
    param([string]$Path, $Value)
    Write-Utf8NoBom $Path (($Value | ConvertTo-Json -Depth 30) + "`n")
}

function Install-WindowsClient {
    param(
        [string]$Version,
        [hashtable]$Settings,
        [string]$ClientPassword,
        [string]$HkCertificate,
        [string]$ClientServer,
        [int]$ClientServerPort,
        [bool]$UseSshEntry,
        [string]$EntryKeyPath = ''
    )
    $clientDir = Join-Path $StateDir "client"
    $downloadDir = Join-Path $StateDir "downloads"
    New-Item -ItemType Directory -Path $clientDir, $downloadDir -Force | Out-Null

    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
    $archive = "sing-box-$Version-windows-$arch.zip"
    $baseUrl = "https://github.com/SagerNet/sing-box/releases/download/v$Version"
    $zipPath = Join-Path $downloadDir $archive

    if (-not (Test-Path -LiteralPath $zipPath)) {
        Write-Host "下载 Windows 客户端 sing-box $Version ..."
        Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/$archive" -OutFile $zipPath
    }
    $release = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v$Version"
    $releaseAsset = $release.assets | Where-Object { $_.name -eq $archive } | Select-Object -First 1
    if (-not $releaseAsset -or $releaseAsset.digest -notmatch '^sha256:([a-fA-F0-9]{64})$') {
        throw "官方 release 元数据中找不到 $archive 的 SHA256"
    }
    $expected = $Matches[1].ToUpperInvariant()
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToUpperInvariant()
    if ($expected -ne $actual) { throw "Windows 客户端 SHA256 校验失败" }

    $extractDir = Join-Path $downloadDir "sing-box-$Version-windows-$arch"
    if (Test-Path -LiteralPath $extractDir) { Remove-Item -LiteralPath $extractDir -Recurse -Force }
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
    $binary = Get-ChildItem -LiteralPath $extractDir -Filter "sing-box.exe" -Recurse | Select-Object -First 1
    if (-not $binary) { throw "压缩包中没有 sing-box.exe" }
    Copy-Item -LiteralPath $binary.FullName -Destination (Join-Path $clientDir "sing-box.exe") -Force
    Copy-Item -LiteralPath $HkCertificate -Destination (Join-Path $clientDir "hk-ca.pem") -Force
    if ($UseSshEntry) {
        Copy-Item -LiteralPath $EntryKeyPath -Destination (Join-Path $clientDir 'entry_ed25519') -Force
        Copy-Item -LiteralPath $KnownHosts -Destination (Join-Path $clientDir 'hk_known_hosts') -Force
        $account = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        & icacls (Join-Path $clientDir 'entry_ed25519') /inheritance:r /grant:r "${account}:F" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "无法收紧客户端 SSH 隧道密钥权限" }
    }

    $hkIp = Get-RequiredSetting $Settings 'HK_PUBLIC_IP'
    $hkPort = [int](Get-RequiredSetting $Settings 'HK_PORT')
    $hkTlsName = Get-RequiredSetting $Settings 'HK_TLS_NAME'
    $localPort = [int](Get-RequiredSetting $Settings 'LOCAL_PROXY_PORT')
    $setSystemProxy = (Get-RequiredSetting $Settings 'SET_SYSTEM_PROXY').ToLowerInvariant() -eq 'true'

    $outbound = [ordered]@{
        type = 'anytls'
        tag = 'to-hk'
        server = $ClientServer
        server_port = $ClientServerPort
        password = $ClientPassword
        idle_session_check_interval = '30s'
        idle_session_timeout = '30s'
        min_idle_session = 2
        tls = [ordered]@{
            enabled = $true
            server_name = $hkTlsName
            certificate_path = 'hk-ca.pem'
        }
    }

    $proxyConfig = [ordered]@{
        log = [ordered]@{ level = 'info'; timestamp = $true }
        inbounds = @(
            [ordered]@{
                type = 'mixed'
                tag = 'mixed-in'
                listen = '127.0.0.1'
                listen_port = $localPort
                set_system_proxy = $setSystemProxy
            }
        )
        outbounds = @($outbound)
        route = [ordered]@{ final = 'to-hk' }
    }

    $testConfig = [ordered]@{
        log = [ordered]@{ level = 'warn'; timestamp = $true }
        inbounds = @(
            [ordered]@{
                type = 'mixed'
                tag = 'mixed-in'
                listen = '127.0.0.1'
                listen_port = $localPort
                set_system_proxy = $false
            }
        )
        outbounds = @($outbound)
        route = [ordered]@{ final = 'to-hk' }
    }

    $tunConfig = [ordered]@{
        log = [ordered]@{ level = 'info'; timestamp = $true }
        dns = [ordered]@{
            servers = @(
                [ordered]@{
                    type = 'tls'
                    tag = 'remote-dns'
                    server = '1.1.1.1'
                    server_port = 853
                    detour = 'to-hk'
                    tls = [ordered]@{ enabled = $true; server_name = 'cloudflare-dns.com' }
                }
            )
            final = 'remote-dns'
            strategy = 'ipv4_only'
        }
        inbounds = @(
            [ordered]@{
                type = 'tun'
                tag = 'tun-in'
                interface_name = 'nimdavps'
                address = @('172.19.0.1/30')
                mtu = 1500
                auto_route = $true
                strict_route = $true
                stack = 'mixed'
            },
            [ordered]@{
                type = 'mixed'
                tag = 'mixed-in'
                listen = '127.0.0.1'
                listen_port = $localPort
                set_system_proxy = $false
            }
        )
        outbounds = @($outbound)
        route = [ordered]@{ auto_detect_interface = $true; final = 'to-hk' }
    }

    Write-JsonFile (Join-Path $clientDir 'config-proxy.json') $proxyConfig
    Write-JsonFile (Join-Path $clientDir 'config-test.json') $testConfig
    Write-JsonFile (Join-Path $clientDir 'config-tun.json') $tunConfig

    $useTunnelLiteral = if ($UseSshEntry) { '$true' } else { '$false' }
    $entryTunnelPort = 1443
    $launcher = @"
param(
    [ValidateSet('Proxy', 'Tun')]
    [string]`$Mode = 'Proxy'
)
`$ErrorActionPreference = 'Stop'
Set-Location `$PSScriptRoot
`$useTunnel = $useTunnelLiteral
`$tunnel = `$null
try {
    if (`$useTunnel) {
        `$ssh = (Get-Command ssh.exe -ErrorAction Stop).Source
        `$sshArgs = @(
            '-NT', '-L', '127.0.0.1:${entryTunnelPort}:127.0.0.1:$hkPort',
            '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes',
            '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=15',
            '-o', 'ServerAliveCountMax=3', '-o', 'TCPKeepAlive=yes',
            '-o', 'StrictHostKeyChecking=yes', '-o', 'UserKnownHostsFile=hk_known_hosts',
            '-i', 'entry_ed25519', 'root@$hkIp'
        )
        `$tunnel = Start-Process -FilePath `$ssh -ArgumentList `$sshArgs -WorkingDirectory `$PSScriptRoot -WindowStyle Hidden -PassThru
        `$ready = `$false
        foreach (`$attempt in 1..20) {
            Start-Sleep -Milliseconds 250
            if (`$tunnel.HasExited) { break }
            `$tcp = New-Object Net.Sockets.TcpClient
            try {
                `$wait = `$tcp.ConnectAsync('127.0.0.1', $entryTunnelPort)
                if (`$wait.Wait(200) -and `$tcp.Connected) { `$ready = `$true; break }
            } finally { `$tcp.Dispose() }
        }
        if (-not `$ready) { throw 'The restricted SSH entry tunnel did not start.' }
    }

    `$config = if (`$Mode -eq 'Tun') { 'config-tun.json' } else { 'config-proxy.json' }
    & (Join-Path `$PSScriptRoot 'sing-box.exe') check -c (Join-Path `$PSScriptRoot `$config)
    if (`$LASTEXITCODE -ne 0) { throw 'Client configuration check failed.' }
    & (Join-Path `$PSScriptRoot 'sing-box.exe') run -c (Join-Path `$PSScriptRoot `$config)
} finally {
    if (`$tunnel -and -not `$tunnel.HasExited) {
        Stop-Process -Id `$tunnel.Id -Force -ErrorAction SilentlyContinue
    }
}
"@
    Write-Utf8NoBom (Join-Path $clientDir 'start-client.ps1') ($launcher.TrimStart() + "`r`n")

    $startProxy = @"
@echo off
cd /d "%~dp0"
echo NimdaVPS proxy: HTTP and SOCKS5 on 127.0.0.1:$localPort
echo Keep this window open. Press Ctrl+C to stop.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-client.ps1" -Mode Proxy
pause
"@
    Write-Utf8NoBom (Join-Path $clientDir '启动代理.cmd') ($startProxy.TrimStart() + "`r`n")

    $startTunAdmin = @"
`$script = Join-Path `$PSScriptRoot 'start-client.ps1'
Start-Process -Verb RunAs -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', `$script, '-Mode', 'Tun') -WorkingDirectory `$PSScriptRoot
"@
    Write-Utf8NoBom (Join-Path $clientDir 'start-tun-admin.ps1') ($startTunAdmin.TrimStart() + "`r`n")
    $startTun = @"
@echo off
cd /d "%~dp0"
echo Starting NimdaVPS TUN mode as administrator...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-tun-admin.ps1"
"@
    Write-Utf8NoBom (Join-Path $clientDir '启动全局TUN（管理员）.cmd') ($startTun.TrimStart() + "`r`n")

    $testScript = @"
`$ErrorActionPreference = 'Stop'
`$actual = (& curl.exe -fsS --max-time 20 --proxy http://127.0.0.1:$localPort https://api.ipify.org).Trim()
Write-Host "Proxy exit IP: `$actual"
if (`$actual -ne '$(Get-RequiredSetting $Settings 'XJP_PUBLIC_IP')') {
    throw "Unexpected exit IP. Expected $(Get-RequiredSetting $Settings 'XJP_PUBLIC_IP'), got `$actual"
}
Write-Host 'NimdaVPS chain is healthy.' -ForegroundColor Green
"@
    Write-Utf8NoBom (Join-Path $clientDir '测试代理.ps1') ($testScript.TrimStart() + "`r`n")

    $clientReadme = @"
# NimdaVPS Windows 客户端

- 双击 `启动代理.cmd`：在 `127.0.0.1:$localPort` 同时提供 HTTP 和 SOCKS5。
- 双击 `启动全局TUN（管理员）.cmd`：让不支持代理设置的软件也经过双跳链路。
- 代理窗口保持运行；按 Ctrl+C 停止。TUN 模式可在任务管理器结束 sing-box.exe。
- 出口应为 XJP：`$(Get-RequiredSetting $Settings 'XJP_PUBLIC_IP')`。
- 当前入口方式：$(if ($UseSshEntry) { '受限 SSH/22 自动转发（无需开放 HK/443）' } else { 'HK 直连 TCP/TLS' })。

配置和密码只保存在本机 `state` 目录，该目录不会提交到 Git。
"@
    Write-Utf8NoBom (Join-Path $clientDir 'README.md') ($clientReadme.TrimStart() + "`n")

    Push-Location $clientDir
    try {
        & (Join-Path $clientDir 'sing-box.exe') check -c 'config-proxy.json'
        if ($LASTEXITCODE -ne 0) { throw "代理客户端配置检查失败" }
        & (Join-Path $clientDir 'sing-box.exe') check -c 'config-tun.json'
        if ($LASTEXITCODE -ne 0) { throw "TUN 客户端配置检查失败" }
    } finally {
        Pop-Location
    }

    return $clientDir
}

function Test-EndToEnd {
    param(
        [string]$ClientDir,
        [int]$LocalPort,
        [string]$ExpectedExitIp,
        [bool]$UseSshEntry,
        [string]$HkIp,
        [int]$HkPort,
        [int]$EntryTunnelPort = 1443
    )
    $stdout = Join-Path $ClientDir 'test-stdout.log'
    $stderr = Join-Path $ClientDir 'test-stderr.log'
    $process = $null
    $tunnel = $null
    if ($UseSshEntry) {
        $sshArgs = @(
            '-NT', '-L', "127.0.0.1:${EntryTunnelPort}:127.0.0.1:$HkPort",
            '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes',
            '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=15',
            '-o', 'ServerAliveCountMax=3', '-o', 'TCPKeepAlive=yes',
            '-o', 'StrictHostKeyChecking=yes', '-o', 'UserKnownHostsFile=hk_known_hosts',
            '-i', 'entry_ed25519', "root@$HkIp"
        )
        $tunnelProcessArgs = @{
            FilePath = (Get-Command ssh.exe).Source
            ArgumentList = $sshArgs
            WorkingDirectory = $ClientDir
            WindowStyle = 'Hidden'
            PassThru = $true
        }
        $tunnel = Start-Process @tunnelProcessArgs
        $tunnelReady = $false
        foreach ($attempt in 1..20) {
            Start-Sleep -Milliseconds 250
            if ($tunnel.HasExited) { break }
            if (Test-LocalTcp '127.0.0.1' $EntryTunnelPort 200) { $tunnelReady = $true; break }
        }
        if (-not $tunnelReady) { throw "本机到 HK 的受限 SSH 入口隧道未能启动" }
    }
    $processArgs = @{
        FilePath = Join-Path $ClientDir 'sing-box.exe'
        ArgumentList = @('run', '-c', (Join-Path $ClientDir 'config-test.json'))
        WorkingDirectory = $ClientDir
        WindowStyle = 'Hidden'
        PassThru = $true
        RedirectStandardOutput = $stdout
        RedirectStandardError = $stderr
    }
    $process = Start-Process @processArgs
    try {
        $ready = $false
        foreach ($attempt in 1..20) {
            Start-Sleep -Milliseconds 250
            if ($process.HasExited) { break }
            if (Test-LocalTcp '127.0.0.1' $LocalPort 250) { $ready = $true; break }
        }
        if (-not $ready) {
            $details = if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Raw } else { '' }
            throw "本机代理未能启动。$details"
        }

        $actual = (& curl.exe -fsS --max-time 25 --proxy "http://127.0.0.1:$LocalPort" https://api.ipify.org).Trim()
        if ($LASTEXITCODE -ne 0) { throw "通过本机代理访问出口检测服务失败" }
        if ($actual -ne $ExpectedExitIp) {
            throw "出口 IP 不正确：预期 $ExpectedExitIp，实际 $actual"
        }
        Write-Host "端到端验证通过：本机 -> HK -> XJP -> 外网（出口 $actual）" -ForegroundColor Green
    } finally {
        if ($process -and -not $process.HasExited) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            $process.WaitForExit(3000) | Out-Null
        }
        if ($tunnel -and -not $tunnel.HasExited) {
            Stop-Process -Id $tunnel.Id -Force -ErrorAction SilentlyContinue
            $tunnel.WaitForExit(3000) | Out-Null
        }
    }
}

function Main {
    foreach ($command in 'ssh', 'scp') {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
            throw "找不到 $command，请先安装 Windows OpenSSH Client。"
        }
    }
    foreach ($requiredScript in $Installer, $BackhaulInstaller, $ShadowrocketGenerator, $MihomoGenerator) {
        if (-not (Test-Path -LiteralPath $requiredScript -PathType Leaf)) {
            throw "缺少安装脚本：$requiredScript"
        }
    }

    $resolvedConfig = if ([System.IO.Path]::IsPathRooted($ConfigFile)) {
        $ConfigFile
    } else {
        Join-Path $ProjectRoot $ConfigFile
    }
    $settings = Read-EnvFile $resolvedConfig

    foreach ($name in 'HK_PUBLIC_IP', 'HK_PRIVATE_IP', 'XJP_PUBLIC_IP', 'XJP_PRIVATE_IP') {
        Assert-IPv4 $name (Get-RequiredSetting $settings $name)
    }
    foreach ($name in 'HK_PORT', 'XJP_PORT', 'LOCAL_PROXY_PORT') {
        Assert-Port $name (Get-RequiredSetting $settings $name)
    }
    foreach ($name in 'HK_TLS_NAME', 'XJP_TLS_NAME') {
        Assert-TlsName $name (Get-RequiredSetting $settings $name)
    }
    foreach ($name in 'HK_ALLOW_CIDRS', 'XJP_ALLOW_CIDRS') {
        Assert-CidrList $name (Get-RequiredSetting $settings $name)
    }
    $systemProxyValue = (Get-RequiredSetting $settings 'SET_SYSTEM_PROXY').ToLowerInvariant()
    if ($systemProxyValue -notin @('true', 'false')) { throw "SET_SYSTEM_PROXY 必须是 true 或 false" }
    $shadowrocketValue = (Get-Setting $settings 'SHADOWROCKET_ENABLED' 'true').ToLowerInvariant()
    if ($shadowrocketValue -notin @('true', 'false')) { throw "SHADOWROCKET_ENABLED 必须是 true 或 false" }
    $shadowrocketEnabled = $shadowrocketValue -eq 'true'
    $shadowrocketName = Get-Setting $settings 'SHADOWROCKET_NAME' 'NimdaVPS'
    if ($shadowrocketEnabled -and [string]::IsNullOrWhiteSpace($shadowrocketName)) {
        throw "SHADOWROCKET_NAME 不能为空"
    }
    $mihomoValue = (Get-Setting $settings 'MIHOMO_ENABLED' 'true').ToLowerInvariant()
    if ($mihomoValue -notin @('true', 'false')) { throw "MIHOMO_ENABLED 必须是 true 或 false" }
    $mihomoEnabled = $mihomoValue -eq 'true'
    $mihomoName = Get-Setting $settings 'MIHOMO_NAME' 'NimdaVPS'
    if ($mihomoEnabled -and [string]::IsNullOrWhiteSpace($mihomoName)) {
        throw "MIHOMO_NAME 不能为空"
    }
    $mihomoXjpDirectValue = (Get-Setting $settings 'MIHOMO_XJP_DIRECT_ENABLED' 'false').ToLowerInvariant()
    if ($mihomoXjpDirectValue -notin @('true', 'false')) {
        throw "MIHOMO_XJP_DIRECT_ENABLED 必须是 true 或 false"
    }
    $mihomoXjpDirectEnabled = $mihomoXjpDirectValue -eq 'true'
    $versionSetting = Get-RequiredSetting $settings 'SING_BOX_VERSION'
    if ($versionSetting -ne 'latest' -and $versionSetting -notmatch '^v?[0-9]+\.[0-9]+\.[0-9]+$') {
        throw "SING_BOX_VERSION 格式错误：$versionSetting"
    }

    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    $secretsPath = Join-Path $StateDir 'secrets.env'
    if (-not (Test-Path -LiteralPath $secretsPath)) {
        Write-Utf8NoBom $secretsPath ("CLIENT_PASSWORD=$(New-RandomSecret)`nBACKHAUL_PASSWORD=$(New-RandomSecret)`n")
        Write-Host "已生成并保存新的部署口令：state\secrets.env（Git 已忽略）"
    }
    $secrets = Read-EnvFile $secretsPath
    $clientPassword = Get-RequiredSetting $secrets 'CLIENT_PASSWORD'
    $backhaulPassword = Get-RequiredSetting $secrets 'BACKHAUL_PASSWORD'

    $hk = @{
        Name = 'HK'
        Target = "$(Get-RequiredSetting $settings 'HK_SSH_USER')@$(Get-RequiredSetting $settings 'HK_PUBLIC_IP')"
        Key = Resolve-LocalFile 'HK_SSH_KEY' (Get-RequiredSetting $settings 'HK_SSH_KEY')
    }
    $xjp = @{
        Name = 'XJP'
        Target = "$(Get-RequiredSetting $settings 'XJP_SSH_USER')@$(Get-RequiredSetting $settings 'XJP_PUBLIC_IP')"
        Key = Resolve-LocalFile 'XJP_SSH_KEY' (Get-RequiredSetting $settings 'XJP_SSH_KEY')
    }

    Write-Step "验证 SSH 登录"
    Invoke-Ssh $hk 'test "$(id -u)" -eq 0 && echo "HK SSH OK"'
    Invoke-Ssh $xjp 'test "$(id -u)" -eq 0 && echo "XJP SSH OK"'

    $remoteState = Join-Path $StateDir 'remote'
    $certState = Join-Path $StateDir 'certs'
    New-Item -ItemType Directory -Path $remoteState, $certState -Force | Out-Null

    Write-Step "部署 XJP 出口节点"
    $xjpEnv = Join-Path $remoteState 'xjp.env'
    Write-NodeEnv $xjpEnv ([ordered]@{
        ROLE = 'xjp'
        LISTEN_ADDRESS = '::'
        LISTEN_PORT = Get-RequiredSetting $settings 'XJP_PORT'
        PASSWORD = $backhaulPassword
        TLS_SERVER_NAME = Get-RequiredSetting $settings 'XJP_TLS_NAME'
        SING_BOX_VERSION = $versionSetting
        ALLOW_CIDRS = Get-RequiredSetting $settings 'XJP_ALLOW_CIDRS'
    })
    Install-Node $xjp $xjpEnv
    $xjpCert = Join-Path $certState 'xjp-ca.pem'
    Copy-FromNode $xjp '/etc/nimdavps/cert.pem' $xjpCert

    Write-Step "选择 HK -> XJP 链路地址"
    $xjpPort = [int](Get-RequiredSetting $settings 'XJP_PORT')
    $xjpPrivate = Get-RequiredSetting $settings 'XJP_PRIVATE_IP'
    $xjpPublic = Get-RequiredSetting $settings 'XJP_PUBLIC_IP'
    $useSshBackhaul = $false
    $sshBackhaulPort = 18443
    if (Test-RemoteTcp $hk $xjpPrivate $xjpPort) {
        $upstreamHost = $xjpPrivate
        Write-Host "内网 TCP 可达，回程使用 $xjpPrivate`:$xjpPort" -ForegroundColor Green
    } elseif (Test-RemoteTcp $hk $xjpPublic $xjpPort) {
        $upstreamHost = $xjpPublic
        Write-Host "内网不可达，自动回退到公网 TCP $xjpPublic`:$xjpPort" -ForegroundColor Yellow
    } else {
        $useSshBackhaul = $true
        $upstreamHost = '127.0.0.1'
        Write-Host "业务端口不可达，自动回退到受限 SSH TCP 隧道（XJP/22）。" -ForegroundColor Yellow
        Prepare-SshBackhaul $hk $xjp $settings $remoteState
        $xjpListenAddress = if ($mihomoXjpDirectEnabled) { '::' } else { '127.0.0.1' }
        if ($mihomoXjpDirectEnabled) {
            Write-Host "SSH 回退已选定；XJP 同时保留公网监听，供 Clash/Mihomo 直连优先策略使用。"
        } else {
            Write-Host "SSH 回退已选定，将 XJP 业务端口收紧为仅监听 127.0.0.1。"
        }
        Write-NodeEnv $xjpEnv ([ordered]@{
            ROLE = 'xjp'
            LISTEN_ADDRESS = $xjpListenAddress
            LISTEN_PORT = Get-RequiredSetting $settings 'XJP_PORT'
            PASSWORD = $backhaulPassword
            TLS_SERVER_NAME = Get-RequiredSetting $settings 'XJP_TLS_NAME'
            SING_BOX_VERSION = $versionSetting
            ALLOW_CIDRS = Get-RequiredSetting $settings 'XJP_ALLOW_CIDRS'
        })
        Install-Node $xjp $xjpEnv
    }

    Write-Step "部署 HK 入口节点"
    $hkEnv = Join-Path $remoteState 'hk.env'
    Write-NodeEnv $hkEnv ([ordered]@{
        ROLE = 'hk'
        LISTEN_ADDRESS = '::'
        LISTEN_PORT = Get-RequiredSetting $settings 'HK_PORT'
        PASSWORD = $clientPassword
        TLS_SERVER_NAME = Get-RequiredSetting $settings 'HK_TLS_NAME'
        SING_BOX_VERSION = $versionSetting
        ALLOW_CIDRS = Get-RequiredSetting $settings 'HK_ALLOW_CIDRS'
        UPSTREAM_HOST = $upstreamHost
        UPSTREAM_PORT = if ($useSshBackhaul) { $sshBackhaulPort } else { Get-RequiredSetting $settings 'XJP_PORT' }
        UPSTREAM_PASSWORD = $backhaulPassword
        UPSTREAM_TLS_NAME = Get-RequiredSetting $settings 'XJP_TLS_NAME'
        UPSTREAM_CA_TEMP = '/tmp/nimdavps-upstream-ca.pem'
    })
    Install-Node $hk $hkEnv $xjpCert
    if ($useSshBackhaul) {
        Enable-SshBackhaul $hk $settings $remoteState $sshBackhaulPort
    }
    $hkCert = Join-Path $certState 'hk-ca.pem'
    Copy-FromNode $hk '/etc/nimdavps/cert.pem' $hkCert

    $hkPublic = Get-RequiredSetting $settings 'HK_PUBLIC_IP'
    $hkPort = [int](Get-RequiredSetting $settings 'HK_PORT')
    $useSshEntry = $false
    $entryKeyPath = ''
    $clientServer = $hkPublic
    $clientServerPort = $hkPort
    if (-not (Test-LocalTcp $hkPublic $hkPort 5000)) {
        $useSshEntry = $true
        $clientServer = '127.0.0.1'
        $clientServerPort = 1443
        Write-Host "本机无法直连 HK/$hkPort，自动启用受限 SSH/22 入口隧道。" -ForegroundColor Yellow
        $entryKeyPath = Prepare-ClientSshEntry $hk $settings $remoteState
    }

    if ($SkipClient) {
        Write-Host "已跳过 Windows 客户端生成。" -ForegroundColor Yellow
        return
    }

    Write-Step "生成 Windows HTTP/SOCKS5 与 TUN 客户端"
    $versionOutput = Invoke-SshCapture $xjp '/usr/local/bin/sing-box version'
    $versionMatch = [regex]::Match($versionOutput, 'sing-box version ([0-9]+\.[0-9]+\.[0-9]+)')
    if (-not $versionMatch.Success) { throw "无法识别服务器 sing-box 版本：$versionOutput" }
    $installedVersion = $versionMatch.Groups[1].Value
    $clientDir = Install-WindowsClient $installedVersion $settings $clientPassword $hkCert $clientServer $clientServerPort $useSshEntry $entryKeyPath

    if ($shadowrocketEnabled) {
        Write-Step "生成 Shadowrocket AnyTLS 二维码"
        $shadowrocketDir = Join-Path $StateDir 'shadowrocket'
        if ($useSshEntry) {
            New-Item -ItemType Directory -Path $shadowrocketDir -Force | Out-Null
            foreach ($name in 'shadowrocket-anytls.png', 'shadowrocket-anytls.svg', 'shadowrocket-anytls.txt', 'certificate-sha256.txt') {
                $stalePath = Join-Path $shadowrocketDir $name
                if (Test-Path -LiteralPath $stalePath) { Remove-Item -LiteralPath $stalePath -Force }
            }
            $mobileReadme = @(
                '# Shadowrocket 客户端尚未生成',
                '',
                '当前 Windows 客户端通过本机 SSH/22 隧道连接 HK，手机无法复用 127.0.0.1:1443。',
                '',
                "请先在云安全组和服务器防火墙中允许手机网络访问 HK TCP/$hkPort，然后重新运行 deploy.ps1。当部署输出显示 HK 直连 TCP/TLS 后，本目录会生成可扫描的二维码。"
            ) -join "`n"
            Write-Utf8NoBom (Join-Path $shadowrocketDir 'README.md') ($mobileReadme + "`n")
            Write-Host "未生成 Shadowrocket 二维码：HK/$hkPort 当前只能通过 Windows SSH 隧道访问。" -ForegroundColor Yellow
        } else {
            $shadowrocketBundle = New-ShadowrocketClientBundle `
                -OutputDir $shadowrocketDir `
                -DownloadDir (Join-Path $StateDir 'downloads') `
                -Server $hkPublic `
                -Port $hkPort `
                -Password $clientPassword `
                -TlsName (Get-RequiredSetting $settings 'HK_TLS_NAME') `
                -CertificatePath $hkCert `
                -NodeName $shadowrocketName `
                -ExpectedExitIp (Get-RequiredSetting $settings 'XJP_PUBLIC_IP')
            Write-Host "Shadowrocket 二维码：$($shadowrocketBundle.QrCode)" -ForegroundColor Green
        }
    }

    if ($mihomoEnabled) {
        Write-Step "生成 Clash/Mihomo 分流配置"
        $mihomoDir = Join-Path $StateDir 'mihomo'
        if ($useSshEntry) {
            New-Item -ItemType Directory -Path $mihomoDir -Force | Out-Null
            $staleConfig = Join-Path $mihomoDir 'config.yaml'
            if (Test-Path -LiteralPath $staleConfig) { Remove-Item -LiteralPath $staleConfig -Force }
            $mihomoReadme = @(
                '# Clash/Mihomo 客户端尚未生成',
                '',
                '当前 Windows 客户端通过本机 SSH/22 隧道连接 HK；通用 Clash/Mihomo 配置无法自行建立该 SSH 入口隧道。',
                '',
                "请先允许本机访问 HK TCP/$hkPort，然后重新运行 deploy.ps1。"
            ) -join "`n"
            Write-Utf8NoBom (Join-Path $mihomoDir 'README.md') ($mihomoReadme + "`n")
            Write-Host "未生成 Clash/Mihomo 配置：HK/$hkPort 当前只能通过 Windows SSH 隧道访问。" -ForegroundColor Yellow
        } else {
            $mihomoBundle = New-MihomoClientBundle `
                -OutputDir $mihomoDir `
                -Server $hkPublic `
                -Port $hkPort `
                -Password $clientPassword `
                -TlsName (Get-RequiredSetting $settings 'HK_TLS_NAME') `
                -CertificatePath $hkCert `
                -NodeName $mihomoName `
                -MixedPort ([int](Get-RequiredSetting $settings 'LOCAL_PROXY_PORT')) `
                -ExpectedExitIp (Get-RequiredSetting $settings 'XJP_PUBLIC_IP') `
                -XjpDirectEnabled $mihomoXjpDirectEnabled `
                -XjpServer (Get-RequiredSetting $settings 'XJP_PUBLIC_IP') `
                -XjpPort ([int](Get-RequiredSetting $settings 'XJP_PORT')) `
                -XjpPassword $backhaulPassword `
                -XjpTlsName (Get-RequiredSetting $settings 'XJP_TLS_NAME') `
                -XjpCertificatePath $xjpCert
            Write-Host "Clash/Mihomo 配置：$($mihomoBundle.Config)" -ForegroundColor Green
        }
    }

    if (-not $SkipEndToEndTest) {
        Write-Step "执行端到端出口验证"
        Test-EndToEnd $clientDir ([int](Get-RequiredSetting $settings 'LOCAL_PROXY_PORT')) (Get-RequiredSetting $settings 'XJP_PUBLIC_IP') $useSshEntry $hkPublic $hkPort
    }

    Write-Host "`n部署完成。客户端目录：$clientDir" -ForegroundColor Green
    Write-Host "普通模式：双击 启动代理.cmd；全局模式：双击 启动全局TUN（管理员）.cmd"
}

try {
    Main
} catch {
    Write-Host "`n部署失败：$($_.Exception.Message)" -ForegroundColor Red
    Write-Host "服务器日志：ssh 到对应节点后运行 journalctl -u nimdavps -n 100 --no-pager"
    exit 1
}
