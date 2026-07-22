# Shadowrocket client bundle generation helpers.
# The QR payload is generated locally and is never sent to an online service.

Set-StrictMode -Version Latest

$script:QrCodePackageVersion = '3.0.0'
$script:QrCodePackageSha256 = 'D6A8CE420BC011A6E83002CA82F568E2076D581B519FD478E8DEA043B754D50E'
$script:QrCodePackageUrl = "https://api.nuget.org/v3-flatcontainer/net.codecrete.qrcodegenerator/$($script:QrCodePackageVersion)/net.codecrete.qrcodegenerator.$($script:QrCodePackageVersion).nupkg"

function Write-ShadowrocketUtf8NoBom {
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

function Get-CertificateSha256Fingerprint {
    param([Parameter(Mandatory = $true)][string]$CertificatePath)

    if (-not (Test-Path -LiteralPath $CertificatePath -PathType Leaf)) {
        throw "Shadowrocket 证书不存在：$CertificatePath"
    }

    $pem = [System.IO.File]::ReadAllText($CertificatePath)
    $match = [regex]::Match(
        $pem,
        '-----BEGIN CERTIFICATE-----(?<Body>.*?)-----END CERTIFICATE-----',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    if (-not $match.Success) {
        throw "Shadowrocket 证书不是有效的 PEM 证书：$CertificatePath"
    }

    try {
        $der = [Convert]::FromBase64String(($match.Groups['Body'].Value -replace '\s', ''))
    } catch {
        throw "Shadowrocket 证书的 Base64 内容无效：$CertificatePath"
    }

    $certificate = $null
    try {
        $certificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$der)
    } catch {
        throw "Shadowrocket 证书的 DER 内容无效：$CertificatePath"
    } finally {
        if ($certificate) { $certificate.Dispose() }
    }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha256.ComputeHash($der)
    } finally {
        $sha256.Dispose()
    }
    return -join ($hash | ForEach-Object { $_.ToString('x2') })
}

function Get-QrCodeGeneratorAssembly {
    param([Parameter(Mandatory = $true)][string]$DownloadDir)

    New-Item -ItemType Directory -Path $DownloadDir -Force | Out-Null
    $packageName = "net.codecrete.qrcodegenerator.$($script:QrCodePackageVersion).nupkg"
    $packagePath = Join-Path $DownloadDir $packageName
    if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) {
        Write-Host "下载二维码生成库 $($script:QrCodePackageVersion) ..."
        Invoke-WebRequest -UseBasicParsing -Uri $script:QrCodePackageUrl -OutFile $packagePath
    }

    $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $packagePath).Hash.ToUpperInvariant()
    if ($actualHash -ne $script:QrCodePackageSha256) {
        throw "二维码生成库 SHA256 校验失败：$packagePath"
    }

    $extractDir = Join-Path $DownloadDir "qrcodegenerator-$($script:QrCodePackageVersion)"
    $assemblyPath = Join-Path $extractDir 'lib\netstandard2.0\QrCodeGenerator.dll'
    if (-not (Test-Path -LiteralPath $assemblyPath -PathType Leaf)) {
        if (Test-Path -LiteralPath $extractDir) {
            Remove-Item -LiteralPath $extractDir -Recurse -Force
        }
        New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($packagePath, $extractDir)
    }

    if (-not (Test-Path -LiteralPath $assemblyPath -PathType Leaf)) {
        throw "二维码生成库中缺少 netstandard2.0 程序集：$assemblyPath"
    }
    return $assemblyPath
}

function New-ShadowrocketClientBundle {
    param(
        [Parameter(Mandatory = $true)][string]$OutputDir,
        [Parameter(Mandatory = $true)][string]$DownloadDir,
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][string]$TlsName,
        [Parameter(Mandatory = $true)][string]$CertificatePath,
        [Parameter(Mandatory = $true)][string]$NodeName,
        [Parameter(Mandatory = $true)][string]$ExpectedExitIp
    )

    if ([string]::IsNullOrWhiteSpace($Password)) { throw 'Shadowrocket AnyTLS 口令不能为空' }
    if ([string]::IsNullOrWhiteSpace($NodeName)) { throw 'SHADOWROCKET_NAME 不能为空' }
    if ($Port -lt 1 -or $Port -gt 65535) { throw "Shadowrocket 端口无效：$Port" }

    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    $fingerprint = Get-CertificateSha256Fingerprint $CertificatePath
    $encodedPassword = [Uri]::EscapeDataString($Password)
    $encodedTlsName = [Uri]::EscapeDataString($TlsName)
    $encodedNodeName = [Uri]::EscapeDataString($NodeName)

    # Shadowrocket needs allow-insecure for a self-signed CA, while fingerprint
    # keeps server identity pinned. Both known fingerprint spellings are emitted
    # because AnyTLS only standardizes sni/insecure and clients use extensions.
    $uri = 'anytls://{0}@{1}:{2}/?sni={3}&insecure=1&udp=1&fingerprint={4}&tls_fingerprint={4}#{5}' -f `
        $encodedPassword, $Server, $Port, $encodedTlsName, $fingerprint, $encodedNodeName

    $assemblyPath = Get-QrCodeGeneratorAssembly $DownloadDir
    if (-not ([System.Management.Automation.PSTypeName]'Net.Codecrete.QrCodeGenerator.QrCode').Type) {
        Add-Type -Path $assemblyPath
    }

    $qr = [Net.Codecrete.QrCodeGenerator.QrCode]::EncodeText(
        $uri,
        [Net.Codecrete.QrCodeGenerator.QrCode+Ecc]::Medium
    )
    $png = $qr.ToPngBitmap(4, 12, 0, 16777215)
    [System.IO.File]::WriteAllBytes((Join-Path $OutputDir 'shadowrocket-anytls.png'), $png)
    Write-ShadowrocketUtf8NoBom (Join-Path $OutputDir 'shadowrocket-anytls.svg') ($qr.ToSvgString(4) + "`n")
    Write-ShadowrocketUtf8NoBom (Join-Path $OutputDir 'shadowrocket-anytls.txt') ($uri + "`n")
    Write-ShadowrocketUtf8NoBom (Join-Path $OutputDir 'certificate-sha256.txt') ($fingerprint + "`n")

    $readme = @(
        '# NimdaVPS Shadowrocket 客户端',
        '',
        '1. 将 Shadowrocket 更新到支持 AnyTLS 的版本（建议使用 App Store 最新版）。',
        '2. 在电脑上打开 shadowrocket-anytls.png，在 Shadowrocket 首页点击左上角扫码按钮。',
        '3. 导入后先打开节点详情，确认“证书指纹/Fingerprint”不是空白，并与 certificate-sha256.txt 完全一致。',
        "4. 选择该节点并连接；预期公网出口为 XJP：$ExpectedExitIp。",
        '',
        "节点入口：${Server}:$Port，TLS SNI：$TlsName。",
        '',
        '服务端使用固定自签名证书。二维码中的 insecure=1 仅用于绕过系统 CA 链验证，服务器身份仍由 SHA-256 指纹固定；如果导入后指纹字段为空，请不要连接，先升级 Shadowrocket 后重新扫描。',
        '',
        '二维码、URI 和口令属于敏感凭据。不要上传网盘、聊天群或在线二维码解析网站；不再使用时请删除副本。'
    ) -join "`n"
    Write-ShadowrocketUtf8NoBom (Join-Path $OutputDir 'README.md') ($readme + "`n")

    return [ordered]@{
        Directory = $OutputDir
        QrCode = Join-Path $OutputDir 'shadowrocket-anytls.png'
        Uri = $uri
        Fingerprint = $fingerprint
    }
}
