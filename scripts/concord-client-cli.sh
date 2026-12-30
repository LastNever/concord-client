#!/bin/sh
# Concord Client CLI — universal service & diagnostic helper
# Works across systemd, OpenWrt procd, Alpine OpenRC, and standalone Linux.
set -eu

REPO="LastNever/concord-client"
SERVICE_NAME="concord-client"
ENV_FILE="/etc/concord-client/env"
BIN_WEBUI="/usr/local/bin/concord-webui"
INITD_SCRIPT="/etc/init.d/${SERVICE_NAME}"

read_env() {
  key="$1"
  def="${2:-}"
  if [ -f "$ENV_FILE" ]; then
    val="$(grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d '\r' || true)"
    if [ -n "$val" ]; then
      echo "$val"
      return
    fi
  fi
  echo "$def"
}

detect_init() {
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    echo "systemd"
  elif [ -f /etc/rc.common ] && [ -x /sbin/procd ]; then
    echo "procd"
  elif [ -x /sbin/openrc-run ] || command -v rc-service >/dev/null 2>&1; then
    echo "openrc"
  else
    echo "none"
  fi
}

INIT_SYSTEM="$(detect_init)"
PORT="$(read_env CONCORD_WEB_PORT 8080)"
DATA_DIR="$(read_env CONCORD_DATA_DIR /var/lib/concord-client)"

detect_host_ip() {
  ip_out=""
  if command -v ip >/dev/null 2>&1; then
    ip_out="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
    if [ -z "$ip_out" ]; then
      ip_out="$(ip -4 addr show scope global 2>/dev/null | awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}' || true)"
    fi
  fi
  if [ -z "$ip_out" ] && command -v hostname >/dev/null 2>&1; then
    ip_out="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  echo "${ip_out:-127.0.0.1}"
}

http_get() {
  url="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --noproxy '*' --max-time 3 "$url" 2>/dev/null || true
  elif command -v wget >/dev/null 2>&1; then
    http_proxy="" https_proxy="" all_proxy="" wget -q -O - "$url" 2>/dev/null || true
  elif command -v uclient-fetch >/dev/null 2>&1; then
    http_proxy="" https_proxy="" uclient-fetch -q -O - "$url" 2>/dev/null || true
  fi
}

usage() {
  cat <<'EOF'
Concord Client CLI — universal management across Linux & routers

Usage: concord-client <command> [args...]

Commands:
  info           Show Web UI URL, init system, core version, health & paths
  status         Show service running status
  start          Start concord-client service
  stop           Stop concord-client service
  restart        Restart concord-client service
  logs           Follow live logs (journalctl / logread / openrc log)
  secret         Print current Web UI login password
  run            Run concord-webui in foreground with /etc/concord-client/env
  upgrade [...]  Re-run official installer to upgrade (preserves config & data)
  uninstall      Run concord-client-uninstall (passes extra flags like --keep-data)
EOF
}

cmd="${1:-help}"
if [ $# -gt 0 ]; then
  shift
fi

case "$cmd" in
  status)
    case "$INIT_SYSTEM" in
      systemd) systemctl status "$SERVICE_NAME" --no-pager ;;
      procd)
        if pgrep -f "$BIN_WEBUI" >/dev/null 2>&1; then
          echo "concord-client is running (procd)"
          ps w | grep -E "concord-webui|${DATA_DIR}/bin/concord" | grep -v grep || true
        else
          echo "concord-client is NOT running (procd)"
          exit 3
        fi
        ;;
      openrc)  rc-service "$SERVICE_NAME" status ;;
      *)
        if pgrep -f "$BIN_WEBUI" >/dev/null 2>&1; then
          echo "concord-client is running"
        else
          echo "concord-client is NOT running"
          exit 3
        fi
        ;;
    esac
    ;;
  start)
    case "$INIT_SYSTEM" in
      systemd) systemctl start "$SERVICE_NAME" ;;
      procd)   "$INITD_SCRIPT" start ;;
      openrc)  rc-service "$SERVICE_NAME" start ;;
      *)       echo "No init system detected; use 'concord-client run'." >&2; exit 1 ;;
    esac
    ;;
  stop)
    case "$INIT_SYSTEM" in
      systemd) systemctl stop "$SERVICE_NAME" ;;
      procd)   "$INITD_SCRIPT" stop ;;
      openrc)  rc-service "$SERVICE_NAME" stop ;;
      *)       echo "No init system detected." >&2; exit 1 ;;
    esac
    ;;
  restart)
    case "$INIT_SYSTEM" in
      systemd) systemctl restart "$SERVICE_NAME" ;;
      procd)   "$INITD_SCRIPT" restart ;;
      openrc)  rc-service "$SERVICE_NAME" restart ;;
      *)       echo "No init system detected; use 'concord-client run'." >&2; exit 1 ;;
    esac
    ;;
  logs)
    case "$INIT_SYSTEM" in
      systemd) exec journalctl -u "$SERVICE_NAME" -f ;;
      procd)
        if command -v logread >/dev/null 2>&1; then
          exec logread -f -e concord
        else
          echo "logread not found." >&2; exit 1
        fi
        ;;
      openrc)
        exec tail -n 100 -f /var/log/concord-client.log
        ;;
      *)
        echo "No managed log source detected." >&2; exit 1 ;;
    esac
    ;;
  secret)
    env_sec="$(read_env CONCORD_WEB_SECRET '')"
    if [ -n "$env_sec" ]; then
      echo "$env_sec"
    elif [ -f "${DATA_DIR}/state/web_secret" ]; then
      tr -d ' \r\n' < "${DATA_DIR}/state/web_secret"
      echo ""
    else
      echo "No secret found (CONCORD_NO_AUTH may be enabled, or service not started yet)." >&2
      exit 1
    fi
    ;;
  info)
    host_ip="$(detect_host_ip)"
    core_ver="unknown"
    [ -f "${DATA_DIR}/bin/concord-version" ] && core_ver="$(tr -d ' \r\n' < "${DATA_DIR}/bin/concord-version")"
    health="$(http_get "http://127.0.0.1:${PORT}/healthz")"
    echo "Web UI:       http://${host_ip}:${PORT}"
    echo "Init system:  ${INIT_SYSTEM}"
    echo "Core version: ${core_ver}"
    echo "Config file:  ${ENV_FILE}"
    echo "Data dir:     ${DATA_DIR}"
    if [ -n "$health" ]; then
      echo "Healthz:      ${health}"
    else
      echo "Healthz:      unreachable (service may be stopped)"
    fi
    ;;
  run)
    if [ -f "$ENV_FILE" ]; then
      set -a
      . "$ENV_FILE"
      set +a
    fi
    exec "$BIN_WEBUI"
    ;;
  upgrade)
    script_url="https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh"
    tmp_script="$(mktemp 2>/dev/null || echo /tmp/concord-client-install.sh)"
    trap 'rm -f "$tmp_script"' EXIT INT TERM
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "$script_url" -o "$tmp_script"
    elif command -v wget >/dev/null 2>&1; then
      wget -q -O "$tmp_script" "$script_url"
    elif command -v uclient-fetch >/dev/null 2>&1; then
      uclient-fetch -q -O "$tmp_script" "$script_url"
    else
      echo "No downloader found (curl/wget/uclient-fetch)." >&2; exit 1
    fi
    exec sh "$tmp_script" "$@"
    ;;
  uninstall)
    if [ -x /usr/local/bin/concord-client-uninstall ]; then
      exec /usr/local/bin/concord-client-uninstall "$@"
    else
      echo "Uninstaller not found at /usr/local/bin/concord-client-uninstall" >&2
      exit 1
    fi
    ;;
  help|-h|--help)
    usage ;;
  *)
    echo "Unknown command: ${cmd}" >&2
    usage >&2
    exit 2 ;;
esac
