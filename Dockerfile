# syntax=docker/dockerfile:1.7

# ==============================================================================
# Stage 1: Build FlClash-inspired React Web UI
# ==============================================================================
FROM --platform=$BUILDPLATFORM node:22-alpine AS web-builder

WORKDIR /src/web
RUN npm install -g pnpm@12

COPY web/package.json web/pnpm-lock.yaml web/pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile

COPY web/ ./
RUN pnpm run build

# ==============================================================================
# Stage 2: Build Static Rust Control Plane (musl) with Embedded Web UI
# ==============================================================================
FROM --platform=$BUILDPLATFORM rust:1-bookworm AS rust-builder

ARG BUILDARCH
ARG TARGETARCH
ARG APP_VERSION=dev

WORKDIR /src/backend

RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends musl-tools; \
    case "${TARGETARCH}" in \
      amd64) \
        rustup target add x86_64-unknown-linux-musl; \
        if [ "${BUILDARCH}" != "amd64" ]; then \
          apt-get install -y --no-install-recommends gcc-x86-64-linux-gnu; \
        fi ;; \
      arm64) \
        rustup target add aarch64-unknown-linux-musl; \
        apt-get install -y --no-install-recommends gcc-aarch64-linux-gnu libc6-dev-arm64-cross ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    rm -rf /var/lib/apt/lists/*

# Pre-build dependencies for optimal Docker layer caching
COPY backend/Cargo.toml backend/Cargo.lock backend/build.rs ./
RUN set -eux; \
    mkdir -p src assets/dist; \
    printf 'fn main() {}\n' > src/main.rs; \
    printf '' > src/lib.rs; \
    printf '<!doctype html><html></html>\n' > assets/dist/index.html; \
    case "${TARGETARCH}" in \
      amd64) RUST_TARGET="x86_64-unknown-linux-musl" ;; \
      arm64) RUST_TARGET="aarch64-unknown-linux-musl" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    if [ "${TARGETARCH}" = "arm64" ]; then \
      export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=aarch64-linux-gnu-gcc; \
      export CC_aarch64_unknown_linux_musl=aarch64-linux-gnu-gcc; \
      export AR_aarch64_unknown_linux_musl=aarch64-linux-gnu-ar; \
      export CFLAGS_aarch64_unknown_linux_musl="-fno-stack-protector"; \
    fi; \
    cargo build --release --locked --target "${RUST_TARGET}"; \
    rm -rf src

# Copy actual Rust sources and built Web UI dist, then compile final static release binary
COPY backend/src ./src
RUN rm -rf ./assets/dist && mkdir -p ./assets/dist
COPY --from=web-builder /src/web/dist/ ./assets/dist/

RUN set -eux; \
    mkdir -p /out; \
    case "${TARGETARCH}" in \
      amd64) RUST_TARGET="x86_64-unknown-linux-musl" ;; \
      arm64) RUST_TARGET="aarch64-unknown-linux-musl" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    if [ "${TARGETARCH}" = "arm64" ]; then \
      export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=aarch64-linux-gnu-gcc; \
      export CC_aarch64_unknown_linux_musl=aarch64-linux-gnu-gcc; \
      export AR_aarch64_unknown_linux_musl=aarch64-linux-gnu-ar; \
      export CFLAGS_aarch64_unknown_linux_musl="-fno-stack-protector"; \
    fi; \
    touch src/main.rs src/lib.rs; \
    APP_VERSION="${APP_VERSION}" cargo build --release --locked --target "${RUST_TARGET}"; \
    cp "target/${RUST_TARGET}/release/concord-webui" /out/concord-webui

# ==============================================================================
# Stage 3: Ultra-Slim Alpine Runtime with Concord musl + jemalloc Low-RSS Core
# ==============================================================================
FROM alpine:3.21 AS runtime

ARG TARGETARCH
ARG CONCORD_VERSION=latest
ARG APP_VERSION=dev

LABEL org.opencontainers.image.title="concord-client" \
      org.opencontainers.image.description="Headless Docker & Web UI client for Concord — built for Linux servers, NAS, and routers" \
      org.opencontainers.image.source="https://github.com/LastNever/concord-client" \
      org.opencontainers.image.licenses="GPL-3.0-or-later" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.concord.core.version="${CONCORD_VERSION}"

RUN apk add --no-cache \
      ca-certificates \
      tzdata \
      libstdc++ \
      libgcc \
      iproute2 \
      nftables \
      iptables \
      curl \
      jq

# Pre-bundle official MetaCubeX geodata so GEOSITE/GEOIP/ASN rules work out of the box
# in regions where direct GitHub access is blocked (the core would otherwise try to
# download GeoSite.dat on first reload and time out, rejecting the whole config).
# Bundled files are copied into /data/concord on boot by concord-webui (never overwriting).
RUN set -eux; \
    mkdir -p /usr/share/concord/geodata; \
    GEODATA_OPTS="-fsSL --retry 5 --retry-delay 2 --retry-all-errors"; \
    curl ${GEODATA_OPTS} "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/release/geosite.dat" -o /usr/share/concord/geodata/GeoSite.dat; \
    curl ${GEODATA_OPTS} "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/release/country.mmdb" -o /usr/share/concord/geodata/Country.mmdb; \
    curl ${GEODATA_OPTS} "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/release/GeoLite2-ASN.mmdb" -o /usr/share/concord/geodata/ASN.mmdb; \
    test "$(stat -c %s /usr/share/concord/geodata/GeoSite.dat)" -gt 1000000; \
    test "$(stat -c %s /usr/share/concord/geodata/Country.mmdb)" -gt 1000000; \
    test "$(stat -c %s /usr/share/concord/geodata/ASN.mmdb)" -gt 100000

# Fetch official concord-net/concord musl build (with jemalloc low-RSS) + libconcord_tsnet.so with strict SHA256 verification
RUN --mount=type=secret,id=github_token \
    set -eux; \
    case "${TARGETARCH}" in \
      amd64) RUST_ARCH="x86_64" ;; \
      arm64) RUST_ARCH="aarch64" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    AUTH_HEADER=""; \
    if [ -s /run/secrets/github_token ]; then \
      AUTH_HEADER="Authorization: Bearer $(cat /run/secrets/github_token)"; \
    fi; \
    if [ "${CONCORD_VERSION}" = "latest" ] || [ -z "${CONCORD_VERSION}" ]; then \
      API_URL="https://api.github.com/repos/concord-net/concord/releases/latest"; \
    else \
      ENCODED_TAG="$(printf '%s' "${CONCORD_VERSION}" | sed 's/+/%2B/g')"; \
      API_URL="https://api.github.com/repos/concord-net/concord/releases/tags/${ENCODED_TAG}"; \
    fi; \
    TMP_DIR="$(mktemp -d)"; \
    CURL_OPTS="-fsSL --retry 5 --retry-delay 2 --retry-all-errors"; \
    if [ -n "${AUTH_HEADER}" ]; then \
      curl ${CURL_OPTS} -H "User-Agent: concord-client" -H "${AUTH_HEADER}" "${API_URL}" -o "${TMP_DIR}/release.json"; \
    else \
      curl ${CURL_OPTS} -H "User-Agent: concord-client" "${API_URL}" -o "${TMP_DIR}/release.json"; \
    fi; \
    TAG_NAME="$(jq -r '.tag_name' "${TMP_DIR}/release.json")"; \
    ASSET_NAME="$(jq -r --arg s "-${RUST_ARCH}-unknown-linux-musl.tar.gz" '.assets[] | select(.name | endswith($s)) | .name' "${TMP_DIR}/release.json" | head -n1)"; \
    ASSET_URL="$(jq -r --arg s "-${RUST_ARCH}-unknown-linux-musl.tar.gz" '.assets[] | select(.name | endswith($s)) | .browser_download_url' "${TMP_DIR}/release.json" | head -n1)"; \
    SUMS_URL="$(jq -r '.assets[] | select(.name == "SHA256SUMS") | .browser_download_url' "${TMP_DIR}/release.json" | head -n1)"; \
    test -n "${ASSET_NAME}" && test "${ASSET_NAME}" != "null"; \
    test -n "${ASSET_URL}" && test "${ASSET_URL}" != "null"; \
    test -n "${SUMS_URL}" && test "${SUMS_URL}" != "null"; \
    curl ${CURL_OPTS} -L "${ASSET_URL}" -o "${TMP_DIR}/${ASSET_NAME}"; \
    curl ${CURL_OPTS} -L "${SUMS_URL}" -o "${TMP_DIR}/SHA256SUMS"; \
    (cd "${TMP_DIR}" && grep -F "${ASSET_NAME}" SHA256SUMS | sha256sum -c -); \
    tar -xzf "${TMP_DIR}/${ASSET_NAME}" -C "${TMP_DIR}"; \
    CONCORD_PATH="$(find "${TMP_DIR}" -maxdepth 3 -type f -name 'concord' | head -n1)"; \
    test -n "${CONCORD_PATH}"; \
    mkdir -p /usr/local/share/concord/seed; \
    install -m 0755 "${CONCORD_PATH}" /usr/local/share/concord/seed/concord; \
    TSNET_PATH="$(find "${TMP_DIR}" -maxdepth 3 -type f -name 'libconcord_tsnet.so' | head -n1 || true)"; \
    if [ -n "${TSNET_PATH}" ]; then \
      install -m 0755 "${TSNET_PATH}" /usr/local/share/concord/seed/libconcord_tsnet.so; \
    fi; \
    printf '%s\n' "${TAG_NAME}" > /usr/local/share/concord/seed/concord-version; \
    printf '%s\n' "${TAG_NAME}" > /etc/concord-version; \
    printf 'mode: rule\nrules:\n  - MATCH,DIRECT\n' > "${TMP_DIR}/smoke.yaml"; \
    LD_LIBRARY_PATH=/usr/local/share/concord/seed /usr/local/share/concord/seed/concord -t -c "${TMP_DIR}/smoke.yaml"; \
    rm -rf "${TMP_DIR}"

COPY --from=rust-builder /out/concord-webui /usr/local/bin/concord-webui

ENV CONCORD_DATA_DIR=/data \
    CONCORD_WEB_PORT=8080 \
    CONCORD_CORE_ADDR=127.0.0.1:9090 \
    CONCORD_SEED_DIR=/usr/local/share/concord/seed \
    CONCORD_GEODATA_DIR=/usr/share/concord/geodata \
    CONCORD_WEB_WORKERS=2 \
    _RJEM_MALLOC_CONF="narenas:1,dirty_decay_ms:0,muzzy_decay_ms:0,tcache:false" \
    TZ=Asia/Shanghai

RUN mkdir -p /data/bin /data/concord /data/state

VOLUME ["/data"]

# 8080: Web UI & Control Plane | 7890: Mixed HTTP/SOCKS5 Proxy | 53: Optional Gateway DNS
EXPOSE 8080/tcp 7890/tcp 7890/udp 53/udp 53/tcp

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${CONCORD_WEB_PORT:-8080}/healthz" || exit 1

ENTRYPOINT ["/usr/local/bin/concord-webui"]
