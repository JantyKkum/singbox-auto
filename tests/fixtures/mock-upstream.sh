#!/usr/bin/env bash
# Lightweight mock of caigouzi121380/singbox-deploy/install-singbox-yyds.sh for tests.
# Redirects all output paths via environment variables and never touches /etc/sing-box.
set -euo pipefail

info() { printf '[MOCK-INFO] %s\n' "$*"; }
warn() { printf '[MOCK-WARN] %s\n' "$*"; }
err()  { printf '[MOCK-ERR] %s\n' "$*" >&2; }

MOCK_ROOT="${MOCK_ROOT:-}"
if [ -z "$MOCK_ROOT" ]; then
    if [ -n "${SINGBOX_CONFIG:-}" ]; then
        MOCK_ROOT="$(dirname "$SINGBOX_CONFIG")"
    else
        MOCK_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mock-singbox.XXXXXX")"
    fi
fi

CONFIG_PATH="${SINGBOX_CONFIG:-${MOCK_ROOT}/config.json}"
PROTOCOL_FILE="${SINGBOX_PROTOCOLS:-${MOCK_ROOT}/.protocols}"
CACHE_FILE="${SINGBOX_CACHE:-${MOCK_ROOT}/.config_cache}"
SB_PATH="${SINGBOX_SB_BIN:-${MOCK_ROOT}/sb}"
CERT_DIR="${SINGBOX_CERT_DIR:-${MOCK_ROOT}/certs}"
URI_FILE_DEFAULT="${SINGBOX_URI_FILE:-${MOCK_ROOT}/uris.txt}"
RELAY_SCRIPT_DEFAULT="${MOCK_ROOT}/relay-install.sh"

# Safety guard: refuse touching real host sing-box paths unless explicitly opted in.
if [ "${MOCK_ALLOW_SYSTEM_PATHS:-0}" != "1" ]; then
    for p in "$CONFIG_PATH" "$PROTOCOL_FILE" "$CACHE_FILE" "$SB_PATH" "$CERT_DIR"; do
        case "$p" in
            /etc/sing-box|/etc/sing-box/*|/usr/local/bin/sb)
                err "Refusing to write to host path in mock-upstream.sh: $p"
                exit 1
                ;;
        esac
    done
fi

mkdir -p "$(dirname "$CONFIG_PATH")" "$(dirname "$PROTOCOL_FILE")" \
         "$(dirname "$CACHE_FILE")" "$(dirname "$SB_PATH")" "$CERT_DIR"

# 1. Select protocols (defaults to HY2 + AnyTLS when non-interactive)
if [ -n "${MOCK_PROTOCOLS:-}" ]; then
    protocol_input="$MOCK_PROTOCOLS"
else
    echo "请输入要部署的协议编号(多个用空格分隔,如: 1 2 4):"
    read -r protocol_input || protocol_input="2 5"
    [ -z "$protocol_input" ] && protocol_input="2 5"
fi

ENABLE_SS=false
ENABLE_HY2=false
ENABLE_TUIC=false
ENABLE_REALITY=false
ENABLE_ANYTLS=false

for num in $protocol_input; do
    case "$num" in
        1) ENABLE_SS=true ;;
        2) ENABLE_HY2=true ;;
        3) ENABLE_TUIC=true ;;
        4) ENABLE_REALITY=true ;;
        5) ENABLE_ANYTLS=true ;;
        *) warn "无效选项: $num" ;;
    esac
done

if ! $ENABLE_SS && ! $ENABLE_HY2 && ! $ENABLE_TUIC && ! $ENABLE_REALITY && ! $ENABLE_ANYTLS; then
    err "未选择任何协议,退出安装"
    exit 1
fi

cat > "$PROTOCOL_FILE" <<EOF
ENABLE_SS=$ENABLE_SS
ENABLE_HY2=$ENABLE_HY2
ENABLE_TUIC=$ENABLE_TUIC
ENABLE_REALITY=$ENABLE_REALITY
ENABLE_ANYTLS=$ENABLE_ANYTLS
EOF

# 2. Custom IP & Reality SNI prompts (anchors 1, 2, 3 match real upstream)
if [ -n "${MOCK_CUSTOM_IP+x}" ]; then
    CUSTOM_IP="$MOCK_CUSTOM_IP"
else
    echo "请输入节点连接 IP 或 DDNS域名(留空默认出口IP):"
    read -r CUSTOM_IP || CUSTOM_IP=""
fi
CUSTOM_IP="$(echo "$CUSTOM_IP" | tr -d '[:space:]')"

REALITY_SNI=""
if $ENABLE_REALITY || $ENABLE_ANYTLS; then
    echo ""
    echo "请输入 Reality 的 SNI(留空默认 addons.mozilla.org):"
    read -r REALITY_SNI || REALITY_SNI=""
    REALITY_SNI="$(echo "${REALITY_SNI:-addons.mozilla.org}" | tr -d '[:space:]')"
else
    REALITY_SNI="addons.mozilla.org"
fi

# 3. Deterministic mock credentials & ports
PORT_SS="${SINGBOX_PORT_SS:-20001}"
SS_METHOD="2022-blake3-aes-128-gcm"
PSK_SS="mockSSPassword1234=="
PORT_HY2="${SINGBOX_PORT_HY2:-20443}"
PSK_HY2="mockHy2Pass+=/123"
PORT_TUIC="${SINGBOX_PORT_TUIC:-20444}"
UUID_TUIC="11111111-2222-3333-4444-555555555555"
PSK_TUIC="mockTuicPass123"
PORT_REALITY="${SINGBOX_PORT_REALITY:-20445}"
UUID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
PORT_ANYTLS="${SINGBOX_PORT_ANYTLS:-20446}"
ANYTLS_USER="mockuser"
ANYTLS_PSK="mockAnyTlsPass123"
REALITY_PK="mock_private_key_base64"
REALITY_PUB="mock_public_key_base64"
REALITY_SID="0123456789abcdef"

if $ENABLE_REALITY || $ENABLE_ANYTLS; then
    printf '%s' "$REALITY_PUB" > "${MOCK_ROOT}/.reality_pub"
    printf '%s' "$REALITY_SID" > "${MOCK_ROOT}/.reality_sid"
fi

if $ENABLE_HY2 || $ENABLE_TUIC; then
    : > "${CERT_DIR}/fullchain.pem"
    : > "${CERT_DIR}/privkey.pem"
fi

# 4. Generate config.json matching upstream structure
create_config() {
    local temp_inbounds="${MOCK_ROOT}/.inbounds.tmp"
    : > "$temp_inbounds"
    local need_comma=false

    if $ENABLE_SS; then
        cat >> "$temp_inbounds" <<EOF
    {
      "type": "shadowsocks",
      "listen": "::",
      "listen_port": $PORT_SS,
      "method": "$SS_METHOD",
      "password": "$PSK_SS",
      "tag": "ss-in"
    }
EOF
        need_comma=true
    fi

    if $ENABLE_HY2; then
        $need_comma && echo "," >> "$temp_inbounds"
        cat >> "$temp_inbounds" <<EOF
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": $PORT_HY2,
      "users": [
        {
          "password": "$PSK_HY2"
        }
      ],
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "${CERT_DIR}/fullchain.pem",
        "key_path": "${CERT_DIR}/privkey.pem"
      }
    }
EOF
        need_comma=true
    fi

    if $ENABLE_TUIC; then
        $need_comma && echo "," >> "$temp_inbounds"
        cat >> "$temp_inbounds" <<EOF
    {
      "type": "tuic",
      "tag": "tuic-in",
      "listen": "::",
      "listen_port": $PORT_TUIC,
      "users": [
        {
          "uuid": "$UUID_TUIC",
          "password": "$PSK_TUIC"
        }
      ],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "${CERT_DIR}/fullchain.pem",
        "key_path": "${CERT_DIR}/privkey.pem"
      }
    }
EOF
        need_comma=true
    fi

    if $ENABLE_REALITY; then
        $need_comma && echo "," >> "$temp_inbounds"
        cat >> "$temp_inbounds" <<EOF
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "::",
      "listen_port": $PORT_REALITY,
      "users": [
        {
          "uuid": "$UUID",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "$REALITY_SNI",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "$REALITY_SNI",
            "server_port": 443
          },
          "private_key": "$REALITY_PK",
          "short_id": ["$REALITY_SID"]
        }
      }
    }
EOF
        need_comma=true
    fi

    if $ENABLE_ANYTLS; then
        $need_comma && echo "," >> "$temp_inbounds"
        cat >> "$temp_inbounds" <<EOF
    {
      "type": "anytls",
      "tag": "anytls-in",
      "listen": "::",
      "listen_port": $PORT_ANYTLS,
      "users": [
        {
          "name": "$ANYTLS_USER",
          "password": "$ANYTLS_PSK"
        }
      ],
      "padding_scheme": [],
      "tls": {
        "enabled": true,
        "server_name": "$REALITY_SNI",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "$REALITY_SNI",
            "server_port": 443
          },
          "private_key": "$REALITY_PK",
          "short_id": [
            "$REALITY_SID"
          ]
        }
      }
    }
EOF
        need_comma=true
    fi

    {
        cat <<'CONFIG_HEAD'
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [
CONFIG_HEAD
        cat "$temp_inbounds"
        cat <<'CONFIG_TAIL'
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct-out"
    }
  ]
}
CONFIG_TAIL
    } > "$CONFIG_PATH"
    rm -f "$temp_inbounds"

    # Intentionally reproduce the upstream bug: REALITY_SNI is written to .config_cache
    # ONLY when ENABLE_REALITY=true, NOT when only ENABLE_ANYTLS=true.
    cat > "$CACHE_FILE" <<CACHEEOF
ENABLE_SS=$ENABLE_SS
ENABLE_HY2=$ENABLE_HY2
ENABLE_TUIC=$ENABLE_TUIC
ENABLE_REALITY=$ENABLE_REALITY
ENABLE_ANYTLS=$ENABLE_ANYTLS
CACHEEOF

    $ENABLE_SS && cat >> "$CACHE_FILE" <<CACHEEOF
SS_PORT=$PORT_SS
SS_PSK=$PSK_SS
SS_METHOD=$SS_METHOD
CACHEEOF

    $ENABLE_HY2 && cat >> "$CACHE_FILE" <<CACHEEOF
HY2_PORT=$PORT_HY2
HY2_PSK=$PSK_HY2
CACHEEOF

    $ENABLE_TUIC && cat >> "$CACHE_FILE" <<CACHEEOF
TUIC_PORT=$PORT_TUIC
TUIC_UUID=$UUID_TUIC
TUIC_PSK=$PSK_TUIC
CACHEEOF

    $ENABLE_REALITY && cat >> "$CACHE_FILE" <<CACHEEOF
REALITY_PORT=$PORT_REALITY
REALITY_UUID=$UUID
REALITY_PK=$REALITY_PK
REALITY_SID=$REALITY_SID
REALITY_PUB=$REALITY_PUB
REALITY_SNI=$REALITY_SNI
CACHEEOF

    $ENABLE_ANYTLS && cat >> "$CACHE_FILE" <<CACHEEOF
ANYTLS_PORT=$PORT_ANYTLS
ANYTLS_USER=$ANYTLS_USER
ANYTLS_PSK=$ANYTLS_PSK
CACHEEOF

    echo "CUSTOM_IP=$CUSTOM_IP" >> "$CACHE_FILE"
}

create_config

# Anchor 4 matching real upstream
echo "   Reality server_name(SNI): ${REALITY_SNI:-addons.mozilla.org}"

# 5. Generate mock sb management script (anchors 5, 6, 7 + hardcoded HY2 URI line)
cat > "$SB_PATH" <<'SB_SCRIPT'
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_PATH="${SINGBOX_CONFIG:-${SCRIPT_DIR}/config.json}"
CACHE_FILE="${SINGBOX_CACHE:-${SCRIPT_DIR}/.config_cache}"
PROTOCOL_FILE="${SINGBOX_PROTOCOLS:-${SCRIPT_DIR}/.protocols}"
URI_FILE="${SINGBOX_URI_FILE:-${SCRIPT_DIR}/uris.txt}"
RELAY_SCRIPT="${MOCK_RELAY_SCRIPT:-${SCRIPT_DIR}/relay-install.sh}"

url_encode() {
    printf "%s" "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's/+/%2B/g' -e 's/\//%2F/g' -e 's/=/%3D/g'
}

read_config() {
    [ -f "$CONFIG_PATH" ] || return 1
    [ -f "$PROTOCOL_FILE" ] && . "$PROTOCOL_FILE"
    [ -f "$CACHE_FILE" ] && . "$CACHE_FILE"

    REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
    ENABLE_ANYTLS="${ENABLE_ANYTLS:-false}"
    CUSTOM_IP="${CUSTOM_IP:-}"

    if [ "${ENABLE_HY2:-false}" = "true" ]; then
        HY2_PORT=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
        HY2_PSK=$(jq -r '.inbounds[] | select(.type=="hysteria2") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
    fi

    if [ "${ENABLE_REALITY:-false}" = "true" ] || [ "${ENABLE_ANYTLS:-false}" = "true" ]; then
        REALITY_SID=$(jq -r '.inbounds[] | select(.tls.reality.enabled == true) | .tls.reality.short_id[0] // empty' "$CONFIG_PATH" | head -n1)
        [ -f "${SCRIPT_DIR}/.reality_pub" ] && REALITY_PUB=$(cat "${SCRIPT_DIR}/.reality_pub")
    fi

    if [ "${ENABLE_REALITY:-false}" = "true" ]; then
        REALITY_PORT=$(jq -r '.inbounds[] | select(.type=="vless") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
        REALITY_UUID=$(jq -r '.inbounds[] | select(.type=="vless") | .users[0].uuid // empty' "$CONFIG_PATH" | head -n1)
    fi

    if [ "${ENABLE_ANYTLS:-false}" = "true" ]; then
        ANYTLS_PORT=$(jq -r '.inbounds[] | select(.type=="anytls") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
        ANYTLS_USER=$(jq -r '.inbounds[] | select(.type=="anytls") | .users[0].name // empty' "$CONFIG_PATH" | head -n1)
        ANYTLS_PSK=$(jq -r '.inbounds[] | select(.type=="anytls") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
    fi
}

generate_uris() {
    read_config || return 1

    if [ -n "${CUSTOM_IP:-}" ]; then
        PUBLIC_IP="$CUSTOM_IP"
    else
        PUBLIC_IP="${MOCK_PUBLIC_IP:-203.0.113.10}"
    fi
    node_suffix="${MOCK_NODE_SUFFIX:-}"

    : > "$URI_FILE"

    if [ "${ENABLE_HY2:-false}" = "true" ]; then
        hy2_encoded=$(url_encode "$HY2_PSK")
        echo "=== Hysteria2 (HY2) ===" >> "$URI_FILE"
        echo "hy2://${hy2_encoded}@${PUBLIC_IP}:${HY2_PORT}/?sni=www.bing.com&alpn=h3&insecure=1#hy2${node_suffix}" >> "$URI_FILE"
        echo "" >> "$URI_FILE"
    fi

    if [ "${ENABLE_REALITY:-false}" = "true" ]; then
        REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
        echo "=== VLESS Reality ===" >> "$URI_FILE"
        echo "vless://${REALITY_UUID}@${PUBLIC_IP}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB:-mockpub}&sid=${REALITY_SID:-mocksid}#reality${node_suffix}" >> "$URI_FILE"
        echo "" >> "$URI_FILE"
    fi

    if [ "${ENABLE_ANYTLS:-false}" = "true" ]; then
        anytls_pass_encoded=$(url_encode "$ANYTLS_PSK")
        echo "=== AnyTLS Reality ===" >> "$URI_FILE"
        echo "anytls://${anytls_pass_encoded}@${PUBLIC_IP}:${ANYTLS_PORT}/?security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB:-mockpub}&sid=${REALITY_SID:-mocksid}#anytls${node_suffix}" >> "$URI_FILE"
        echo "" >> "$URI_FILE"
    fi
}

action_generate_relay() {
    read_config || return 1
    printf 'sni=__REALITY_SNI__\n' > "$RELAY_SCRIPT"
    sed -i "s|__REALITY_SNI__|${REALITY_SNI:-addons.mozilla.org}|g" "$RELAY_SCRIPT"
}

case "${1:-uri}" in
    uri)
        generate_uris
        cat "$URI_FILE"
        ;;
    relay)
        action_generate_relay
        cat "$RELAY_SCRIPT"
        ;;
    *)
        generate_uris
        cat "$URI_FILE"
        ;;
esac
SB_SCRIPT

chmod +x "$SB_PATH"
info "Mock upstream completed in $MOCK_ROOT"
