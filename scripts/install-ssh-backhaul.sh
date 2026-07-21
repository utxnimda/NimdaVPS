#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

readonly APP_NAME="nimdavps"
readonly APP_DIR="/etc/${APP_NAME}"
readonly SERVICE_NAME="${APP_NAME}-backhaul"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_value() {
  local name="$1"
  [[ -n "${!name:-}" ]] || die "missing setting: ${name}"
}

validate_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 1 <= 10#$1 && 10#$1 <= 65535 )) \
    || die "invalid TCP port: $1"
}

authorize_key() {
  require_value PUBLIC_KEY_TEMP
  require_value REMOTE_PORT
  require_value KEY_LABEL
  validate_port "$REMOTE_PORT"
  [[ "$KEY_LABEL" =~ ^nimdavps-[a-z-]+$ ]] || die "invalid key label"
  [[ -s "$PUBLIC_KEY_TEMP" ]] || die "public key is missing: $PUBLIC_KEY_TEMP"

  local key_type key_blob ignored authorized_keys temp_file
  read -r key_type key_blob ignored <"$PUBLIC_KEY_TEMP"
  [[ "$key_type" == "ssh-ed25519" ]] || die "backhaul key must be Ed25519"
  [[ "$key_blob" =~ ^[A-Za-z0-9+/=]+$ ]] || die "invalid SSH public key"

  install -d -o root -g root -m 0700 /root/.ssh
  authorized_keys="/root/.ssh/authorized_keys"
  touch "$authorized_keys"
  chmod 0600 "$authorized_keys"
  temp_file="$(mktemp)"
  grep -v " ${KEY_LABEL}\$" "$authorized_keys" >"$temp_file" || true
  printf '%s %s %s %s\n' \
    "restrict,port-forwarding,permitopen=\"127.0.0.1:${REMOTE_PORT}\",command=\"/usr/bin/false\"" \
    "$key_type" "$key_blob" "$KEY_LABEL" >>"$temp_file"
  install -o root -g root -m 0600 "$temp_file" "$authorized_keys"
  rm -f -- "$temp_file" "$PUBLIC_KEY_TEMP"
  printf '[%s] installed restricted forwarding key: %s\n' "$APP_NAME" "$KEY_LABEL"
}

configure_hk() {
  require_value XJP_HOST
  require_value REMOTE_PORT
  require_value LOCAL_PORT
  require_value KNOWN_HOSTS_TEMP
  validate_port "$REMOTE_PORT"
  validate_port "$LOCAL_PORT"
  [[ "$XJP_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "invalid XJP host"
  id -u "$APP_NAME" >/dev/null 2>&1 || die "the nimdavps service account does not exist"
  [[ -s "${APP_DIR}/backhaul_ed25519" ]] || die "HK backhaul private key is missing"
  [[ -s "$KNOWN_HOSTS_TEMP" ]] || die "pinned SSH known_hosts file is missing"

  install -o root -g "$APP_NAME" -m 0644 "$KNOWN_HOSTS_TEMP" "${APP_DIR}/xjp_known_hosts"
  chown "$APP_NAME":"$APP_NAME" "${APP_DIR}/backhaul_ed25519" "${APP_DIR}/backhaul_ed25519.pub"
  chmod 0600 "${APP_DIR}/backhaul_ed25519"
  chmod 0644 "${APP_DIR}/backhaul_ed25519.pub"

  cat >"/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=NimdaVPS restricted SSH TCP backhaul
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_NAME}
Group=${APP_NAME}
ExecStart=/usr/bin/ssh -NT -L 127.0.0.1:${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT} -o BatchMode=yes -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${APP_DIR}/xjp_known_hosts -i ${APP_DIR}/backhaul_ed25519 root@${XJP_HOST}
Restart=always
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now "$SERVICE_NAME"
  systemctl restart "$SERVICE_NAME"
  sleep 1
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    journalctl -u "$SERVICE_NAME" -n 60 --no-pager >&2
    die "SSH backhaul did not start"
  fi
  rm -f -- "$KNOWN_HOSTS_TEMP"
  printf '[%s] SSH backhaul is active on 127.0.0.1:%s\n' "$APP_NAME" "$LOCAL_PORT"
}

main() {
  [[ $EUID -eq 0 ]] || die "run this installer as root"
  [[ $# -eq 1 && -f "$1" ]] || die "usage: install-ssh-backhaul.sh /path/to/backhaul.env"
  # shellcheck disable=SC1090
  source "$1"
  require_value ROLE

  case "$ROLE" in
    authorize-xjp|authorize-hk) authorize_key ;;
    configure-hk) configure_hk ;;
    *) die "ROLE must be authorize-xjp, authorize-hk, or configure-hk" ;;
  esac
  rm -f -- "$1"
}

main "$@"
