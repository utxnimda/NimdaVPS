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
- 腾讯云安全组未放行 HK/443 和 XJP/8443。
- 脚本已自动使用两段 SSH/22 TCP 回退。
- 端到端出口实测为 XJP 公网 IP `43.160.233.52`。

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
| `SING_BOX_VERSION` | 固定稳定版，或填写 `latest` |
| `*_ALLOW_CIDRS` | firewalld 启用时的来源允许列表 |

部署脚本是幂等的：重复运行会保留证书和口令，更新配置并重启服务。若要轮换所有代理口令，可安全备份后删除本机 `state\secrets.env`，再重新部署所有节点和客户端。

## 使用客户端

部署成功后，客户端位于 `state\client`：

- 双击 `启动代理.cmd`：启动 HTTP 和 SOCKS5，地址均为 `127.0.0.1:7890`。窗口需保持运行。
- 双击 `启动全局TUN（管理员）.cmd`：让不支持代理设置的软件也走双跳链路，需要管理员权限。
- 代理已运行时，可执行 `powershell -File state\client\测试代理.ps1` 检查出口。

普通模式支持浏览器和能够设置 HTTP/SOCKS5 代理的软件。`SET_SYSTEM_PROXY=true` 时会随 sing-box 启停设置/清理 Windows 系统代理。TUN 模式用于没有代理选项的软件；它会接管系统路由，停止对应的 sing-box 进程即可退出。

## 云安全组（可选）

当前部署不要求额外开放端口，因为脚本已自动走 SSH/22。若希望减少一层 SSH 封装，可在腾讯云安全组中设置：

- HK TCP/443：仅允许需要使用代理的固定公网 IP。
- XJP TCP/8443：仅允许 HK 公网 IP；若建立了 VPC 对等连接，再允许 HK 私网网段。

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
- AnyTLS 使用固定的自签名证书，不使用 `insecure: true`。
- Linux 服务使用非 root 的 `nimdavps` 用户运行，仅授予绑定低端口所需能力。
- SSH 主机密钥固定在生成状态中，隧道使用 `StrictHostKeyChecking=yes`。
- 仓库不会保存 `.pem`、`config/deploy.env`、`state` 或生成口令。

请仅在你有权管理的服务器和网络上使用，并遵守所在地法律及云服务商条款。
