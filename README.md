# NimdaVPS

NimdaVPS 是一个可重复部署的双跳 TCP 代理：

```text
Windows 本机
  ├─ HTTP + SOCKS5: 127.0.0.1:7890
  └─ 可选 TUN 全局模式
          │
          ▼
       HK 入口
          │
          ▼
       XJP 出口
          │
          ▼
        Internet
```

两段应用链路均使用 AnyTLS（TLS 加密 TCP），使用随机口令和固定证书验证。脚本不会关闭证书校验，也不会把 SSH 私钥、代理口令或生成的客户端提交到 Git。

## 链路选择

部署器会按以下顺序自动选择可达且稳定的 TCP 路径：

1. `HK → XJP`：XJP 私网 IP → XJP 公网业务端口 → 受限 SSH/22 本地转发。
2. `本机 → HK`：HK 公网业务端口 → 受限 SSH/22 本地转发。

SSH 回退使用单独生成的 Ed25519 密钥。服务器上的授权行带有 `permitopen`、`restrict` 和强制失败命令，只允许转发到指定的本机代理端口，不能用该密钥执行远程命令。

当前这组服务器实测结果：

- HK 与 XJP 的 `10.5.0.8` / `10.3.0.15` 私网不互通。
- 腾讯云轻量云防火墙需放行 HK/443，并仅向授权客户端公网 IP 放行 XJP/8443。
- 本机直连 HK/443；HK 到 XJP 使用受限 SSH/22 TCP 回程。
- 端到端出口实测为 XJP 公网 IP `43.160.233.52`。

启用 `MIHOMO_XJP_DIRECT_ENABLED=true` 后，Clash/Mihomo 客户端会采用另一层自动策略：

```text
本机 ──优先──> XJP ──> Internet
  └──回退──> HK ──SSH TCP 回程──> XJP ──> Internet
```

自动组每 20 秒通过代理访问 HTTPS 探测地址。XJP 直连在 1.5 秒内探测失败时切到 HK 双跳；恢复后重新优先使用 XJP。这个检查反映真实 TCP/TLS/HTTPS 可用性，比 ICMP ping 更接近浏览器和 Codex 的实际体验。

## 一键部署

环境要求：Windows 10/11、PowerShell 5.1+、Windows OpenSSH Client，以及两台使用 systemd 的 Linux 服务器。SSH 用户必须能以 root 登录；当前脚本已适配 OpenCloudOS 9。

```powershell
git clone https://github.com/utxnimda/NimdaVPS.git
cd NimdaVPS
Copy-Item config\example.env config\deploy.env
notepad config\deploy.env
powershell -NoProfile -ExecutionPolicy Bypass -File .\deploy.ps1
```

配置文件的关键字段：

| 字段 | 用途 |
|---|---|
| `HK_PUBLIC_IP` / `XJP_PUBLIC_IP` | SSH 和公网回退地址 |
| `HK_PRIVATE_IP` / `XJP_PRIVATE_IP` | 优先尝试的私网地址 |
| `HK_SSH_KEY` / `XJP_SSH_KEY` | 本机私钥绝对路径；不会上传到 Git |
| `HK_PORT` / `XJP_PORT` | AnyTLS 入口和回程端口 |
| `LOCAL_PROXY_PORT` | 本机 HTTP/SOCKS5 混合端口，默认 7890 |
| `SET_SYSTEM_PROXY` | 普通模式启动时是否自动设置 Windows 系统代理 |
| `SHADOWROCKET_ENABLED` | 是否生成 Shadowrocket AnyTLS 二维码，默认 `true` |
| `SHADOWROCKET_NAME` | 扫码导入后显示的节点名称 |
| `MIHOMO_ENABLED` | 是否生成 Clash/Mihomo 分流配置，默认 `true` |
| `MIHOMO_NAME` | Clash/Mihomo 中显示的节点名称 |
| `MIHOMO_XJP_DIRECT_ENABLED` | 是否让 Clash 优先直连 XJP，失败时回退 HK → XJP |
| `SING_BOX_VERSION` | 固定稳定版，或填写 `latest` |
| `*_ALLOW_CIDRS` | firewalld 启用时的来源允许列表 |

部署脚本是幂等的：重复运行会保留证书和口令，更新配置并重启服务。若要轮换所有代理口令，可安全备份后删除本机 `state\secrets.env`，再重新部署所有节点和客户端。

## 使用客户端

部署成功后，客户端位于 `state\client`：

- 双击 `启动代理.cmd`：启动 HTTP 和 SOCKS5，地址均为 `127.0.0.1:7890`。窗口需保持运行。
- 双击 `启动全局TUN（管理员）.cmd`：让不支持代理设置的软件也走双跳链路，需要管理员权限。
- 代理已运行时，可执行 `powershell -File state\client\测试代理.ps1` 检查出口。

普通模式支持浏览器和能够设置 HTTP/SOCKS5 代理的软件。`SET_SYSTEM_PROXY=true` 时会随 sing-box 启停设置/清理 Windows 系统代理。TUN 模式用于没有代理选项的软件；它会接管系统路由，停止对应的 sing-box 进程即可退出。

## 使用 Clash/Mihomo 分流

HK 入口可直连时，部署器会生成 `state\mihomo\config.yaml`。将它作为本地配置导入使用 Mihomo/Clash Meta 内核的客户端；传统 Clash Premium 内核不支持 AnyTLS。

只需刷新本地配置而不重新部署服务器时，可运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\generate-mihomo.ps1
```

配置默认使用 Rule 模式：

- `PROXY` 默认选择 `NimdaVPS-AUTO`：XJP 直连健康时优先使用，探测失败时自动回退到 HK → XJP；也可在 Clash Verge 中手动强制某条链路。
- `DEFAULT` 默认 DIRECT；Codex 进程固定使用 NimdaVPS，OpenAI、GitHub、Google 和 YouTube 等预置规则走代理，其余流量直连。
- 将 `DEFAULT` 切换为 `PROXY`，未命中直连规则的流量也会走代理。
- 切换客户端到 Global 模式并在 GLOBAL 中选择 NimdaVPS，可让全部被客户端接管的流量走代理。
- 配置还包含从本机 Biuuu 配置整理的常用国外代理、国内直连和广告拦截规则。
- 需要按进程或域名定制时，在 `rules` 顶部添加 `PROCESS-NAME-WILDCARD`、`PROCESS-NAME`、`DOMAIN` 或 `DOMAIN-SUFFIX` 规则。规则按从上到下的顺序匹配。

使用系统代理时，只有遵循系统 HTTP 代理的软件会被接管；开启客户端 TUN 后，进程规则和大多数其它程序流量也会生效。生成配置包含代理口令和证书指纹，`state` 已被 Git 忽略，不要把该文件上传到公开订阅。

## 使用 Shadowrocket

Shadowrocket 需要能够从 iPhone 直接连接 HK 的 AnyTLS 端口，不能使用 Windows 客户端的本机 SSH 隧道。先在云安全组中放行 HK TCP/`HK_PORT`，并让 `HK_ALLOW_CIDRS` 覆盖手机当前网络的公网出口地址；需要蜂窝/Wi-Fi 漫游时可使用 `0.0.0.0/0`，但应妥善保护随机口令和二维码。

部署成功且 HK 入口可直连时，会生成：

- `state\shadowrocket\shadowrocket-anytls.png`：用 Shadowrocket 首页左上角扫码导入。
- `state\shadowrocket\shadowrocket-anytls.txt`：同一节点的 AnyTLS URI，供排障或剪贴板导入。
- `state\shadowrocket\certificate-sha256.txt`：HK 证书固定指纹。
- `state\shadowrocket\README.md`：首次导入检查和使用说明。

扫码后先进入节点详情，确认“证书指纹/Fingerprint”与 `certificate-sha256.txt` 一致，再启用节点。服务端使用固定自签名证书，因此 Shadowrocket 节点允许非系统 CA，但仍通过证书 SHA-256 指纹校验服务器身份。若指纹字段为空，请升级 Shadowrocket 后重新扫描，不要直接连接。

如果部署器只能通过 SSH/22 访问 HK，它不会保留可能误导用户的旧二维码，而会在 `state\shadowrocket\README.md` 写明需要开放的端口。开放后重新运行部署即可生成二维码。

## 云安全组

基础双跳不要求对公网开放 XJP 业务端口，因为脚本可自动走 SSH/22；启用 Clash 的 XJP 直连优先后，才需要向授权客户端开放 XJP/8443。Shadowrocket 等手机客户端必须直连 HK 业务端口。可在腾讯云安全组中设置：

- HK TCP/443：仅允许需要使用代理的固定公网 IP。
- XJP TCP/8443：启用 Clash 的 XJP 直连优先时，仅允许每台授权客户端的公网 IP `/32`；未启用时只允许 HK 公网 IP。若建立了 VPC 对等连接，再允许 HK 私网网段。

重新运行 `deploy.ps1` 后，脚本会自动优先选择新开放的直连路径。不要把 XJP/8443 无限制暴露到公网。

## 运维

查看两台服务器状态：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\status.ps1
```

服务器上常用命令：

```bash
systemctl status nimdavps --no-pager
journalctl -u nimdavps -n 100 --no-pager

# 仅 HK 使用 SSH 回程时存在
systemctl status nimdavps-backhaul --no-pager
journalctl -u nimdavps-backhaul -n 100 --no-pager
```

重新部署前请保留 `state` 目录；其中含随机口令、固定证书、受限入口密钥和生成的客户端。它已被 `.gitignore` 排除，但仍应按敏感数据保护。

## 安全边界

- sing-box 只从其官方 GitHub release 下载，并使用 release API 提供的 SHA256 摘要校验。
- AnyTLS 使用固定的自签名证书。sing-box 客户端直接信任固定 PEM；Shadowrocket 使用非系统 CA 模式并固定证书 SHA-256 指纹。
- 二维码由固定版本、固定 SHA256 的无依赖 `Net.Codecrete.QrCodeGenerator` 在本机生成，不会把 URI 或口令发送给在线二维码服务。
- Linux 服务使用非 root 的 `nimdavps` 用户运行，仅授予绑定低端口所需能力。
- SSH 主机密钥固定在生成状态中，隧道使用 `StrictHostKeyChecking=yes`。
- 仓库不会保存 `.pem`、`config/deploy.env`、`state` 或生成口令。

请仅在你有权管理的服务器和网络上使用，并遵守所在地法律及云服务商条款。
