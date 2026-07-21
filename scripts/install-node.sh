#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

readonly APP_NAME="nimdavps"
readonly APP_DIR="/etc/${APP_NAME}"
readonly BIN_PATH="/usr/local/bin/sing-box"
readonly SERVICE_PATH="/etc/systemd/system/${APP_NAME}.service"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '[%s] %s\n' "${APP_NAME}" "$*"
}

require_value() {
  local name="$1"
  [[ -n "${!name:-}" ]] || die "missing setting: ${name}"
}

validate_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 1 <= 10#$1 && 10#$1 <= 65535 )) \
    || die "invalid TCP port: $1"
}

validate_host() {
  [[ "$1" =~ ^[A-Za-z0-9._:-]+$ ]] || die "invalid host value: $1"
}

validate_tls_name() {
  [[ "$1" =~ ^[A-Za-z0-9.-]+$ ]] || die "invalid TLS name: $1"
}

validate_password() {
  [[ "$1" =~ ^[A-Za-z0-9_+/=-]{20,}$ ]] || die "invalid generated password"
}

resolve_version() {
  if [[ "${SING_BOX_VERSION}" != "latest" ]]; then
    printf '%s' "${SING_BOX_VERSION#v}"
    return
  fi

  local version
  version="$(curl -fsSL --retry 3 --connect-timeout 10 \
    https://api.github.com/repos/SagerNet/sing-box/releases/latest \
    | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"v\([^"]*\)".*/\1/p' \
    | head -n 1)"
  [[ -n "$version" ]] || die "could not resolve the latest sing-box release"
  printf '%s' "$version"
}

install_sing_box() {
  local wanted_version="$1"
  local current_version=""
  if [[ -x "$BIN_PATH" ]]; then
    current_version="$($BIN_PATH version 2>/dev/null | sed -n 's/^sing-box version //p' | head -n 1 || true)"
  fi
  if [[ "$current_version" == "$wanted_version" ]]; then
    log "sing-box ${wanted_version} is already installed"
    return
  fi

  local arch
  case "$(uname -m)" in
    x86_64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) die "unsupported CPU architecture: $(uname -m)" ;;
  esac

  local temp_dir archive package release_json base_url expected
  temp_dir="$(mktemp -d)"
  archive="sing-box-${wanted_version}-linux-${arch}.tar.gz"
  package="sing-box-${wanted_version}-linux-${arch}"
  release_json="release-${wanted_version}.json"
  base_url="https://github.com/SagerNet/sing-box/releases/download/v${wanted_version}"

  cleanup_download() {
    rm -rf -- "$temp_dir"
  }
  trap cleanup_download RETURN

  log "downloading sing-box ${wanted_version} from the official release"
  curl -fL --retry 3 --connect-timeout 15 -o "${temp_dir}/${archive}" "${base_url}/${archive}"
  curl -fL --retry 3 --connect-timeout 15 \
    -o "${temp_dir}/${release_json}" \
    "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v${wanted_version}"
  expected="$(awk -v file="$archive" '
    index($0, "\"name\": \"" file "\"") { found=1; next }
    found && /"digest":[[:space:]]*"sha256:/ {
      sub(/^.*"sha256:/, ""); sub(/".*$/, ""); print; exit
    }
  ' "${temp_dir}/${release_json}")"
  [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || die "release checksum is missing for ${archive}"
  printf '%s  %s\n' "$expected" "${temp_dir}/${archive}" | sha256sum -c -

  tar -xzf "${temp_dir}/${archive}" -C "$temp_dir"
  install -o root -g root -m 0755 "${temp_dir}/${package}/sing-box" "$BIN_PATH"
  trap - RETURN
  cleanup_download
}

ensure_account() {
  if ! id -u "$APP_NAME" >/dev/null 2>&1; then
    useradd --system --home-dir /nonexistent --shell /sbin/nologin "$APP_NAME"
  fi
  install -d -o root -g "$APP_NAME" -m 0750 "$APP_DIR"
}

ensure_certificate() {
  if [[ -s "${APP_DIR}/cert.pem" && -s "${APP_DIR}/key.pem" ]]; then
    log "preserving the existing node certificate"
    return
  fi

  log "creating a self-signed node certificate for certificate pinning"
  openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 \
    -keyout "${APP_DIR}/key.pem" \
    -out "${APP_DIR}/cert.pem" \
    -subj "/CN=${TLS_SERVER_NAME}" \
    -addext "subjectAltName=DNS:${TLS_SERVER_NAME}" >/dev/null 2>&1
  chown root:"$APP_NAME" "${APP_DIR}/cert.pem" "${APP_DIR}/key.pem"
  chmod 0640 "${APP_DIR}/cert.pem" "${APP_DIR}/key.pem"
}

write_xjp_config() {
  cat >"${APP_DIR}/config.json" <<EOF
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "anytls",
      "tag": "from-hk",
      "listen": "${LISTEN_ADDRESS}",
      "listen_port": ${LISTEN_PORT},
      "users": [
        {
          "name": "hk",
          "password": "${PASSWORD}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${TLS_SERVER_NAME}",
        "certificate_path": "${APP_DIR}/cert.pem",
        "key_path": "${APP_DIR}/key.pem"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "internet"
    }
  ],
  "route": {
    "final": "internet"
  }
}
EOF
}

write_hk_config() {
  [[ -s "${UPSTREAM_CA_TEMP}" ]] || die "missing pinned XJP certificate: ${UPSTREAM_CA_TEMP}"
  install -o root -g "$APP_NAME" -m 0640 "${UPSTREAM_CA_TEMP}" "${APP_DIR}/upstream-ca.pem"

  cat >"${APP_DIR}/config.json" <<EOF
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "anytls",
      "tag": "from-client",
      "listen": "${LISTEN_ADDRESS}",
      "listen_port": ${LISTEN_PORT},
      "users": [
        {
          "name": "client",
          "password": "${PASSWORD}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${TLS_SERVER_NAME}",
        "certificate_path": "${APP_DIR}/cert.pem",
        "key_path": "${APP_DIR}/key.pem"
      }
    }
  ],
  "outbounds": [
    {
      "type": "anytls",
      "tag": "to-xjp",
      "server": "${UPSTREAM_HOST}",
      "server_port": ${UPSTREAM_PORT},
      "password": "${UPSTREAM_PASSWORD}",
      "idle_session_check_interval": "30s",
      "idle_session_timeout": "30s",
      "min_idle_session": 2,
      "tls": {
        "enabled": true,
        "server_name": "${UPSTREAM_TLS_NAME}",
        "certificate_path": "${APP_DIR}/upstream-ca.pem"
      }
    }
  ],
  "route": {
    "final": "to-xjp"
  }
}
EOF
}

write_service() {
  cat >"$SERVICE_PATH" <<EOF
[Unit]
Description=NimdaVPS chained proxy node
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_NAME}
Group=${APP_NAME}
ExecStart=${BIN_PATH} run -c ${APP_DIR}/config.json
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
}

configure_firewalld() {
  if ! systemctl is-active --quiet firewalld 2>/dev/null; then
    log "firewalld is inactive; no OS firewall rule was changed"
    return
  fi

  local cidr
  IFS=',' read -r -a cidrs <<<"${ALLOW_CIDRS}"
  for cidr in "${cidrs[@]}"; do
    if [[ "$cidr" == "0.0.0.0/0" ]]; then
      firewall-cmd --permanent --add-port="${LISTEN_PORT}/tcp" >/dev/null
    else
      [[ "$cidr" =~ ^[0-9.]+/[0-9]{1,2}$ ]] || die "invalid allow CIDR: ${cidr}"
      firewall-cmd --permanent \
        --add-rich-rule="rule family=\"ipv4\" source address=\"${cidr}\" port protocol=\"tcp\" port=\"${LISTEN_PORT}\" accept" \
        >/dev/null
    fi
  done
  firewall-cmd --reload >/dev/null
  log "updated firewalld TCP access rules"
}

main() {
  [[ $EUID -eq 0 ]] || die "run this installer as root"
  [[ $# -eq 1 ]] || die "usage: install-node.sh /path/to/node.env"
  [[ -f "$1" ]] || die "node settings file not found: $1"

  # The deployer generates this root-only file from validated values.
  # shellcheck disable=SC1090
  source "$1"

  require_value ROLE
  require_value LISTEN_PORT
  require_value LISTEN_ADDRESS
  require_value PASSWORD
  require_value TLS_SERVER_NAME
  require_value SING_BOX_VERSION
  require_value ALLOW_CIDRS
  [[ "$ROLE" == "hk" || "$ROLE" == "xjp" ]] || die "ROLE must be hk or xjp"
  validate_port "$LISTEN_PORT"
  validate_host "$LISTEN_ADDRESS"
  validate_password "$PASSWORD"
  validate_tls_name "$TLS_SERVER_NAME"

  if [[ "$ROLE" == "hk" ]]; then
    require_value UPSTREAM_HOST
    require_value UPSTREAM_PORT
    require_value UPSTREAM_PASSWORD
    require_value UPSTREAM_TLS_NAME
    require_value UPSTREAM_CA_TEMP
    validate_host "$UPSTREAM_HOST"
    validate_port "$UPSTREAM_PORT"
    validate_password "$UPSTREAM_PASSWORD"
    validate_tls_name "$UPSTREAM_TLS_NAME"
  fi

  command -v curl >/dev/null || die "curl is required"
  command -v openssl >/dev/null || die "openssl is required"
  command -v sha256sum >/dev/null || die "sha256sum is required"
  command -v systemctl >/dev/null || die "systemd is required"

  local version
  version="$(resolve_version)"
  install_sing_box "$version"
  ensure_account
  ensure_certificate

  if [[ "$ROLE" == "xjp" ]]; then
    write_xjp_config
  else
    write_hk_config
  fi
  chown root:"$APP_NAME" "${APP_DIR}/config.json"
  chmod 0640 "${APP_DIR}/config.json"

  "$BIN_PATH" check -c "${APP_DIR}/config.json"
  write_service
  systemctl daemon-reload
  systemctl enable --now "$APP_NAME"
  systemctl restart "$APP_NAME"
  configure_firewalld

  systemctl is-active --quiet "$APP_NAME" || {
    journalctl -u "$APP_NAME" -n 60 --no-pager >&2
    die "${APP_NAME} did not start"
  }

  rm -f -- "$1" "${UPSTREAM_CA_TEMP:-}"
  log "${ROLE} node is active on TCP ${LISTEN_PORT} (sing-box ${version})"
}

main "$@"
