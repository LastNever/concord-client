#!/bin/sh
set -eu

# ==============================================================================
# Concord Client — Universal Linux & Router One-Click Native Installer
# Supports: Debian / Ubuntu / Alpine / Rocky / Alma / Armbian / OpenWrt / ImmortalWrt
# Architectures: x86_64 (amd64), aarch64 (arm64) — Zero glibc dependency (musl)
# Init systems: systemd, OpenWrt procd, Alpine OpenRC (auto-detected)
# ==============================================================================

REPO="LastNever/concord-client"
VERSION="${CONCORD_CLIENT_VERSION:-latest}"
WEB_PORT="${CONCORD_WEB_PORT:-}"
WEB_SECRET="${CONCORD_WEB_SECRET:-}"
DATA_DIR="${CONCORD_DATA_DIR:-}"
PROXY="${CONCORD_PROXY:-}"
MIRROR="${CONCORD_GITHUB_MIRROR:-}"
NO_START=0
LITE_MODE=0
NO_TSNET=0
NO_ASN=0
UPGRADE_CORE=0

PORT_EXPLICIT=0
SECRET_EXPLICIT=0
DATA_DIR_EXPLICIT=0

SERVICE_NAME="concord-client"
SYSTEMD_UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
INITD_SCRIPT="/etc/init.d/${SERVICE_NAME}"
ENV_DIR="/etc/concord-client"
ENV_FILE="${ENV_DIR}/env"
BIN_DIR="/usr/local/bin"
LIB_DIR="/usr/local/lib/concord-client"
MUSL_DIR="${LIB_DIR}/musl"
SHARE_DIR="/usr/local/share/concord-client"

info()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
error() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; }
die()   { error "$*"; exit 1; }

usage() {
  cat <<'EOF'
Usage / 用法: install.sh [OPTIONS]

Install or upgrade concord-client natively on any Linux server, NAS, soft router,
or OpenWrt/ImmortalWrt router (amd64 / arm64, self-contained musl, zero glibc deps).

Options / 参数:
  --port <PORT>          Web UI port (default: 8080) / Web 面板端口（默认 8080）
  --secret <SECRET>      Web UI login password (auto-generated if omitted) / 面板密码
  --data-dir <DIR>       Persistent data directory (default: /var/lib/concord-client;
                         on routers you can point this to USB/TF storage, e.g. /mnt/sda1/concord)
  --lite                 Router flash-saving mode: skip libconcord_tsnet.so & ASN.mmdb (~57MB total)
                         路由器精简模式（跳过 18MB tsnet 库与 8.7MB ASN 库，省 ~27MB 空间）
  --no-tsnet             Skip installing libconcord_tsnet.so (saves ~18MB)
  --no-asn               Skip installing ASN.mmdb (saves ~8.7MB)
  --upgrade-core         Also overwrite existing persisted concord core with the bundled version
  --version <TAG>        Release tag to install (default: latest) / 指定版本号
  --proxy <URL>          HTTP/HTTPS/SOCKS5 proxy for download / 下载代理
  --mirror <URL>         Optional GitHub download mirror prefix (e.g. https://ghfast.top)
  --no-start             Install binaries and service files without starting / 仅安装不启动
  -h, --help             Show this help message / 显示帮助信息
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port)
      [ $# -ge 2 ] || die "--port requires a value"
      WEB_PORT="$2"; PORT_EXPLICIT=1; shift 2 ;;
    --secret)
      [ $# -ge 2 ] || die "--secret requires a value"
      WEB_SECRET="$2"; SECRET_EXPLICIT=1; shift 2 ;;
    --data-dir)
      [ $# -ge 2 ] || die "--data-dir requires a value"
      DATA_DIR="$2"; DATA_DIR_EXPLICIT=1; shift 2 ;;
    --lite)
      LITE_MODE=1; NO_TSNET=1; NO_ASN=1; shift ;;
    --no-tsnet)
      NO_TSNET=1; shift ;;
    --no-asn)
      NO_ASN=1; shift ;;
    --upgrade-core)
      UPGRADE_CORE=1; shift ;;
    --version)
      [ $# -ge 2 ] || die "--version requires a value"
      VERSION="$2"; shift 2 ;;
    --proxy)
      [ $# -ge 2 ] || die "--proxy requires a value"
      PROXY="$2"; shift 2 ;;
    --mirror)
      [ $# -ge 2 ] || die "--mirror requires a value"
      MIRROR="$2"; shift 2 ;;
    --no-start)
      NO_START=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      die "Unknown option: $1 (use --help for usage)" ;;
  esac
done

[ "$(uname -s)" = "Linux" ] || die "This installer only supports Linux."
[ "$(id -u)" -eq 0 ] || die "Please run as root (e.g. curl ... | sudo sh)."

command -v tar >/dev/null 2>&1 || die "Required command not found: tar"

detect_downloader() {
  if command -v curl >/dev/null 2>&1; then
    echo "curl"
  elif command -v wget >/dev/null 2>&1; then
    echo "wget"
  elif command -v uclient-fetch >/dev/null 2>&1; then
    echo "uclient-fetch"
  else
    die "No downloader found (need curl, wget, or uclient-fetch)."
  fi
}

DOWNLOADER="$(detect_downloader)"

fetch_file() {
  url="$1"
  out="$2"
  attempt=1
  while [ "$attempt" -le 4 ]; do
    case "$DOWNLOADER" in
      curl)
        if [ -n "$PROXY" ]; then
          curl -fsSL --connect-timeout 15 -x "$PROXY" "$url" -o "$out" && return 0
        else
          curl -fsSL --connect-timeout 15 "$url" -o "$out" && return 0
        fi
        ;;
      wget)
        if [ -n "$PROXY" ]; then
          http_proxy="$PROXY" https_proxy="$PROXY" all_proxy="$PROXY" \
            wget -q -O "$out" "$url" && return 0
        else
          wget -q -O "$out" "$url" && return 0
        fi
        ;;
      uclient-fetch)
        if [ -n "$PROXY" ]; then
          http_proxy="$PROXY" https_proxy="$PROXY" \
            uclient-fetch -q -O "$out" "$url" && return 0
        else
          uclient-fetch -q -O "$out" "$url" && return 0
        fi
        ;;
    esac
    [ "$attempt" -lt 4 ] && sleep 2
    attempt=$((attempt + 1))
  done
  return 1
}

http_probe_ok() {
  url="$1"
  case "$DOWNLOADER" in
    curl)
      curl -fsS --noproxy '*' --max-time 2 "$url" >/dev/null 2>&1
      ;;
    wget)
      http_proxy="" https_proxy="" all_proxy="" wget -q -O /dev/null "$url" >/dev/null 2>&1
      ;;
    uclient-fetch)
      http_proxy="" https_proxy="" uclient-fetch -q -O /dev/null "$url" >/dev/null 2>&1
      ;;
  esac
}

verify_sha256() {
  file="$1"
  sums_file="$2"
  asset_name="$3"

  expected="$(awk -v f="$asset_name" '
    {
      name=$2
      sub(/^\*/, "", name)
      sub(/^\.\//, "", name)
      if (name == f) { print tolower($1); exit }
    }
  ' "$sums_file")"
  [ -n "$expected" ] || die "SHA256SUMS does not contain ${asset_name}"

  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | awk '{print tolower($1)}')"
  elif command -v openssl >/dev/null 2>&1; then
    actual="$(openssl dgst -sha256 "$file" | awk '{print tolower($NF)}')"
  else
    warn "sha256sum/openssl not found; skipping checksum verification."
    return 0
  fi

  [ "$actual" = "$expected" ] || die "SHA256 mismatch for ${asset_name} (expected ${expected}, got ${actual})"
}

ensure_dir() {
  mode="$1"
  dir="$2"
  mkdir -p "$dir"
  chmod "$mode" "$dir"
}

install_file() {
  mode="$1"
  src="$2"
  dst="$3"
  cp -f "$src" "$dst"
  chmod "$mode" "$dst"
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
info "Detected init system: ${INIT_SYSTEM} (downloader: ${DOWNLOADER})"

detect_arch() {
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)  echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) die "Unsupported CPU architecture: ${machine} (supported: x86_64/amd64, aarch64/arm64)" ;;
  esac
}

ARCH="$(detect_arch)"
case "$ARCH" in
  amd64) LD_NAME="ld-musl-x86_64.so.1" ;;
  arm64) LD_NAME="ld-musl-aarch64.so.1" ;;
esac
ASSET_NAME="concord-client-linux-${ARCH}.tar.gz"

# Resolve target DATA_DIR early so we can check disk space & detect upgrade cleanly
read_env_key() {
  key="$1"
  [ -f "$ENV_FILE" ] || return 0
  grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d '\r' || true
}

EXISTING_PORT="$(read_env_key CONCORD_WEB_PORT)"
EXISTING_DATA_DIR="$(read_env_key CONCORD_DATA_DIR)"

if [ "$DATA_DIR_EXPLICIT" -eq 0 ]; then
  if [ -n "$EXISTING_DATA_DIR" ]; then
    DATA_DIR="$EXISTING_DATA_DIR"
  else
    DATA_DIR="/var/lib/concord-client"
  fi
fi

# Warn early on routers with limited flash space
check_disk_space() {
  target="$1"
  probe="$target"
  while [ ! -d "$probe" ] && [ "$probe" != "/" ]; do
    probe="$(dirname "$probe")"
  done
  avail_kb="$(df -k "$probe" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  case "$avail_kb" in
    ''|*[!0-9]*) return 0 ;;
  esac
  avail_mb=$((avail_kb / 1024))
  if [ "$avail_mb" -lt 95 ] && [ "$LITE_MODE" -eq 0 ]; then
    warn "Low free space on ${probe} (${avail_mb} MiB available)."
    warn "Tip: pass --lite (saves ~27MB) or --data-dir /mnt/usb/concord-client to store data on external storage."
  fi
}
check_disk_space "$DATA_DIR"

build_download_url() {
  path="$1"
  base="https://github.com/${REPO}/releases"
  if [ "$VERSION" = "latest" ]; then
    full="${base}/latest/download/${path}"
  else
    full="${base}/download/${VERSION}/${path}"
  fi
  if [ -n "$MIRROR" ]; then
    trimmed="${MIRROR%/}"
    echo "${trimmed}/${full}"
  else
    echo "$full"
  fi
}

TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t concord-client)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

ASSET_URL="$(build_download_url "$ASSET_NAME")"
SUMS_URL="$(build_download_url "SHA256SUMS")"

info "Downloading ${ASSET_NAME} (version=${VERSION}, arch=${ARCH})..."
fetch_file "$ASSET_URL" "${TMP_DIR}/${ASSET_NAME}" || die "Failed to download ${ASSET_URL}"
fetch_file "$SUMS_URL" "${TMP_DIR}/SHA256SUMS" || die "Failed to download ${SUMS_URL}"

info "Verifying SHA256 checksum..."
verify_sha256 "${TMP_DIR}/${ASSET_NAME}" "${TMP_DIR}/SHA256SUMS" "$ASSET_NAME"
ok "SHA256 checksum verified."

tar -xzf "${TMP_DIR}/${ASSET_NAME}" -C "$TMP_DIR"

[ -f "${TMP_DIR}/concord-webui" ] || die "Release archive missing concord-webui binary."
[ -f "${TMP_DIR}/concord" ] || die "Release archive missing concord binary."

IS_UPGRADE=0
if [ -f "${BIN_DIR}/concord-webui" ] || [ -f "$SYSTEMD_UNIT" ] || [ -f "$INITD_SCRIPT" ]; then
  IS_UPGRADE=1
fi

stop_existing_service() {
  case "$INIT_SYSTEM" in
    systemd)
      if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        info "Stopping existing ${SERVICE_NAME} systemd service before upgrading..."
        systemctl stop "$SERVICE_NAME" || true
      fi
      ;;
    procd)
      if [ -x "$INITD_SCRIPT" ]; then
        info "Stopping existing ${SERVICE_NAME} procd service before upgrading..."
        "$INITD_SCRIPT" stop 2>/dev/null || true
      fi
      ;;
    openrc)
      if [ -x "$INITD_SCRIPT" ]; then
        info "Stopping existing ${SERVICE_NAME} OpenRC service before upgrading..."
        rc-service "$SERVICE_NAME" stop 2>/dev/null || true
      fi
      ;;
  esac
}

stop_existing_service

info "Installing static concord-webui & self-contained low-RSS musl runtime..."
ensure_dir 0755 "$BIN_DIR"
ensure_dir 0755 "$LIB_DIR"
ensure_dir 0755 "$MUSL_DIR"
ensure_dir 0755 "$ENV_DIR"
ensure_dir 0755 "$DATA_DIR"
ensure_dir 0755 "${DATA_DIR}/bin"
ensure_dir 0755 "${DATA_DIR}/state"
ensure_dir 0755 "${DATA_DIR}/concord"

install_file 0755 "${TMP_DIR}/concord-webui" "${BIN_DIR}/concord-webui"

if [ -d "${TMP_DIR}/musl" ]; then
  for f in "${TMP_DIR}/musl/"*; do
    [ -f "$f" ] || continue
    install_file 0755 "$f" "${MUSL_DIR}/$(basename "$f")"
  done
fi

if [ -f "${TMP_DIR}/concord-client-cli.sh" ]; then
  install_file 0755 "${TMP_DIR}/concord-client-cli.sh" "${BIN_DIR}/concord-client"
fi
if [ -f "${TMP_DIR}/uninstall.sh" ]; then
  install_file 0755 "${TMP_DIR}/uninstall.sh" "${BIN_DIR}/concord-client-uninstall"
fi

# On OpenWrt / minimal routers /usr/local/bin is often not in PATH; expose CLI in /usr/bin
if [ "$INIT_SYSTEM" = "procd" ] && [ -d /usr/bin ]; then
  [ -x "${BIN_DIR}/concord-client" ] && ln -sf "${BIN_DIR}/concord-client" /usr/bin/concord-client
  [ -x "${BIN_DIR}/concord-client-uninstall" ] && ln -sf "${BIN_DIR}/concord-client-uninstall" /usr/bin/concord-client-uninstall
fi

# Install Concord core directly into <DATA_DIR>/bin (no duplicate seed waste on routers!)
# Preserves user's in-panel upgraded musl core unless missing, incompatible (e.g. legacy glibc), or --upgrade-core.
CORE_BIN="${DATA_DIR}/bin/concord"
NEED_INSTALL_CORE=0
if [ ! -f "$CORE_BIN" ] || [ "$UPGRADE_CORE" -eq 1 ]; then
  NEED_INSTALL_CORE=1
else
  if [ -x "${MUSL_DIR}/${LD_NAME}" ]; then
    if ! "${MUSL_DIR}/${LD_NAME}" --library-path "${DATA_DIR}/bin:${MUSL_DIR}" "$CORE_BIN" --version >/dev/null 2>&1; then
      warn "Existing ${CORE_BIN} is incompatible with the musl runtime (likely legacy glibc); updating to musl core..."
      NEED_INSTALL_CORE=1
    fi
  elif ! "$CORE_BIN" --version >/dev/null 2>&1; then
    NEED_INSTALL_CORE=1
  fi
fi

if [ "$NEED_INSTALL_CORE" -eq 1 ]; then
  info "Installing Concord musl core into ${DATA_DIR}/bin..."
  install_file 0755 "${TMP_DIR}/concord" "$CORE_BIN"
  if [ "$NO_TSNET" -eq 0 ] && [ -f "${TMP_DIR}/libconcord_tsnet.so" ]; then
    install_file 0755 "${TMP_DIR}/libconcord_tsnet.so" "${DATA_DIR}/bin/libconcord_tsnet.so"
  elif [ "$NO_TSNET" -eq 1 ]; then
    rm -f "${DATA_DIR}/bin/libconcord_tsnet.so"
  fi
  if [ -f "${TMP_DIR}/concord-version" ]; then
    install_file 0644 "${TMP_DIR}/concord-version" "${DATA_DIR}/bin/concord-version"
  fi
else
  info "Preserving existing compatible Concord core in ${DATA_DIR}/bin (pass --upgrade-core to overwrite)."
fi

# Remove legacy duplicate seed/geodata copies from pre-v0.2.5 installs to reclaim ~76MB
rm -rf "${SHARE_DIR}/seed" "${SHARE_DIR}/geodata" "${LIB_DIR}/libconcord_tsnet.so" 2>/dev/null || true

# Install geodata directly into <DATA_DIR>/concord without overwriting user-updated databases
if [ -d "${TMP_DIR}/geodata" ]; then
  for f in GeoSite.dat Country.mmdb ASN.mmdb; do
    if [ "$f" = "ASN.mmdb" ] && [ "$NO_ASN" -eq 1 ]; then
      continue
    fi
    if [ -f "${TMP_DIR}/geodata/${f}" ] && [ ! -s "${DATA_DIR}/concord/${f}" ]; then
      install_file 0644 "${TMP_DIR}/geodata/${f}" "${DATA_DIR}/concord/${f}"
    fi
  done
fi

# Upsert /etc/concord-client/env preserving user customizations on upgrade
upsert_env_key() {
  key="$1"
  val="$2"
  touch "$ENV_FILE"
  if grep -q "^${key}=" "$ENV_FILE" 2>/dev/null; then
    escaped="$(printf '%s' "$val" | sed 's/[&/\]/\\&/g')"
    sed -i "s|^${key}=.*|${key}=${escaped}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
  fi
}

if [ "$PORT_EXPLICIT" -eq 0 ]; then
  if [ -n "$EXISTING_PORT" ]; then
    WEB_PORT="$EXISTING_PORT"
  else
    WEB_PORT="8080"
  fi
fi

if [ ! -f "$ENV_FILE" ]; then
  printf '# Concord Client runtime configuration\n' > "$ENV_FILE"
fi
# Clean up legacy keys from pre-v0.2.5 installs
sed -i '\|^CONCORD_BIN=/usr/local/bin/concord$|d' "$ENV_FILE" 2>/dev/null || true
sed -i '\|^CONCORD_SEED_DIR=|d' "$ENV_FILE" 2>/dev/null || true
sed -i '\|^CONCORD_GEODATA_DIR=|d' "$ENV_FILE" 2>/dev/null || true

upsert_env_key "CONCORD_WEB_PORT" "$WEB_PORT"
upsert_env_key "CONCORD_DATA_DIR" "$DATA_DIR"
if ! grep -q "^CONCORD_CORE_ADDR=" "$ENV_FILE" 2>/dev/null; then
  upsert_env_key "CONCORD_CORE_ADDR" "127.0.0.1:9090"
fi
upsert_env_key "CONCORD_MUSL_DIR" "$MUSL_DIR"
if ! grep -q "^CONCORD_WEB_WORKERS=" "$ENV_FILE" 2>/dev/null; then
  upsert_env_key "CONCORD_WEB_WORKERS" "2"
fi
if [ "$SECRET_EXPLICIT" -eq 1 ] && [ -n "$WEB_SECRET" ]; then
  upsert_env_key "CONCORD_WEB_SECRET" "$WEB_SECRET"
fi
chmod 0600 "$ENV_FILE"

EFFECTIVE_PORT="$(read_env_key CONCORD_WEB_PORT)"
EFFECTIVE_PORT="${EFFECTIVE_PORT:-8080}"
EFFECTIVE_DATA_DIR="$(read_env_key CONCORD_DATA_DIR)"
EFFECTIVE_DATA_DIR="${EFFECTIVE_DATA_DIR:-/var/lib/concord-client}"
EFFECTIVE_SECRET_SET=0
if grep -Eq '^CONCORD_WEB_SECRET=.+' "$ENV_FILE" 2>/dev/null; then
  EFFECTIVE_SECRET_SET=1
fi

install_systemd_service() {
  info "Installing systemd unit at ${SYSTEMD_UNIT}..."
  cat > "$SYSTEMD_UNIT" <<EOF
[Unit]
Description=Concord Client (Rust Control Plane & Proxy Core)
Documentation=https://github.com/${REPO}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_DIR}/concord-webui
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
KillMode=control-group
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$SYSTEMD_UNIT"
  systemctl daemon-reload
  if [ "$NO_START" -eq 0 ]; then
    info "Enabling and starting ${SERVICE_NAME} (systemd)..."
    systemctl enable --now "$SERVICE_NAME"
  fi
}

install_procd_service() {
  info "Installing OpenWrt procd init script at ${INITD_SCRIPT}..."
  cat > "$INITD_SCRIPT" <<EOF
#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

ENV_FILE="${ENV_FILE}"
BIN="${BIN_DIR}/concord-webui"

start_service() {
  procd_open_instance concord-client
  procd_set_param command "\$BIN"
  if [ -f "\$ENV_FILE" ]; then
    while IFS= read -r line || [ -n "\$line" ]; do
      case "\$line" in
        ''|'#'*) continue ;;
      esac
      procd_append_param env "\$line"
    done < "\$ENV_FILE"
  fi
  procd_set_param respawn 3600 5 5
  procd_set_param limits nofile="65536 65536"
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_set_param file "\$ENV_FILE"
  procd_close_instance
}

service_triggers() {
  procd_add_reload_trigger "network"
}
EOF
  chmod 0755 "$INITD_SCRIPT"
  if [ "$NO_START" -eq 0 ]; then
    info "Enabling and starting ${SERVICE_NAME} (OpenWrt procd)..."
    "$INITD_SCRIPT" enable
    "$INITD_SCRIPT" restart
  fi
}

install_openrc_service() {
  info "Installing OpenRC init script at ${INITD_SCRIPT}..."
  cat > "$INITD_SCRIPT" <<EOF
#!/sbin/openrc-run

name="concord-client"
description="Concord Client (Rust Control Plane & Proxy Core)"
command="${BIN_DIR}/concord-webui"
command_background=true
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="/var/log/concord-client.log"
error_log="/var/log/concord-client.log"
rc_ulimit="-n 65536"

depend() {
  need net
  after firewall
}

start_pre() {
  if [ -f "${ENV_FILE}" ]; then
    set -a
    . "${ENV_FILE}"
    set +a
  fi
}
EOF
  chmod 0755 "$INITD_SCRIPT"
  if [ "$NO_START" -eq 0 ]; then
    info "Enabling and starting ${SERVICE_NAME} (OpenRC)..."
    rc-update add "$SERVICE_NAME" default >/dev/null 2>&1 || true
    rc-service "$SERVICE_NAME" restart
  fi
}

case "$INIT_SYSTEM" in
  systemd) install_systemd_service ;;
  procd)   install_procd_service ;;
  openrc)  install_openrc_service ;;
  none)
    warn "No supported init system detected (systemd / OpenWrt procd / OpenRC)."
    warn "Binaries and config are installed; start manually with: concord-client run"
    NO_START=1
    ;;
esac

if [ "$NO_START" -eq 1 ]; then
  ok "Installation complete (service not started)."
  case "$INIT_SYSTEM" in
    systemd) echo "  Start manually: systemctl enable --now ${SERVICE_NAME}" ;;
    procd)   echo "  Start manually: ${INITD_SCRIPT} enable && ${INITD_SCRIPT} start" ;;
    openrc)  echo "  Start manually: rc-update add ${SERVICE_NAME} default && rc-service ${SERVICE_NAME} start" ;;
    none)    echo "  Start manually: ${BIN_DIR}/concord-client run" ;;
  esac
  exit 0
fi

HEALTH_URL="http://127.0.0.1:${EFFECTIVE_PORT}/healthz"
READY=0
i=0
while [ "$i" -lt 20 ]; do
  if http_probe_ok "$HEALTH_URL"; then
    READY=1
    break
  fi
  sleep 1
  i=$((i + 1))
done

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

HOST_IP="$(detect_host_ip)"

echo ""
if [ "$READY" -eq 1 ]; then
  if [ "$IS_UPGRADE" -eq 1 ]; then
    ok "concord-client upgraded and healthy! / 升级完成并运行正常！"
  else
    ok "concord-client installed and healthy! / 安装完成并运行正常！"
  fi
else
  warn "Service started but ${HEALTH_URL} did not respond within 20s."
  warn "Check logs with: concord-client logs"
fi

echo "  Web UI:      http://${HOST_IP}:${EFFECTIVE_PORT}"
echo "  Init system: ${INIT_SYSTEM}"
echo "  Config file: ${ENV_FILE}"
echo "  Data dir:    ${EFFECTIVE_DATA_DIR}"
if [ "$EFFECTIVE_SECRET_SET" -eq 1 ]; then
  echo "  Auth secret: configured via CONCORD_WEB_SECRET in ${ENV_FILE}"
elif [ -f "${EFFECTIVE_DATA_DIR}/state/web_secret" ]; then
  echo "  Auth secret: $(tr -d ' \r\n' < "${EFFECTIVE_DATA_DIR}/state/web_secret")"
  echo "               (saved at ${EFFECTIVE_DATA_DIR}/state/web_secret)"
else
  echo "  Auth secret: run 'concord-client secret' or 'concord-client logs'"
fi
echo "  CLI helper:  concord-client {info|status|restart|stop|logs|secret|upgrade|uninstall}"

if [ "$INIT_SYSTEM" = "procd" ]; then
  echo ""
  info "OpenWrt router notes / 路由器提示:"
  if [ ! -e /dev/net/tun ]; then
    warn "  - /dev/net/tun not found; for transparent gateway (TUN) run: opkg update && opkg install kmod-tun"
  fi
  echo "  - If enabling Transparent Gateway (DNS :53), make sure dnsmasq does not occupy port 53 (or forward dnsmasq to Concord DNS)."
fi
