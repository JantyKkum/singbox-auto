#!/usr/bin/env bash
# ==============================================================================
# hooks/hy2-acme.sh - Hysteria 2 Real ACME Certificate & Masquerade Post-Hook
# ==============================================================================
# Zero Python dependency. Pure Bash + jq + openssl + curl.
# Compatible with Alpine (OpenRC), Debian, Ubuntu, and RedHat (systemd).
#
# Can be executed standalone or invoked by deploy-sb-sni.sh as a post-hook.
# Supports unit testing via: SB_SNI_LIB_ONLY=1 source hooks/hy2-acme.sh
# ==============================================================================

# --- Default Paths (overridable via environment variables for test isolation) ---
SINGBOX_CONFIG="${SINGBOX_CONFIG:-/etc/sing-box/config.json}"
SINGBOX_PROTOCOLS="${SINGBOX_PROTOCOLS:-/etc/sing-box/.protocols}"
SINGBOX_CACHE="${SINGBOX_CACHE:-/etc/sing-box/.config_cache}"
SINGBOX_SB_BIN="${SINGBOX_SB_BIN:-/usr/local/bin/sb}"
SINGBOX_CERT_DIR="${SINGBOX_CERT_DIR:-/etc/sing-box/certs}"
SINGBOX_ACME_DATA_DIR="${SINGBOX_ACME_DATA_DIR:-/var/lib/sing-box/acme}"
SINGBOX_BIN="${SINGBOX_BIN:-sing-box}"

# --- Business Environment Variables ---
HY2_DOMAIN="${HY2_DOMAIN:-}"
HY2_CERT_ENGINE="${HY2_CERT_ENGINE:-auto}"     # auto | native | acme.sh
CF_Token="${CF_Token:-}"
CF_Account_ID="${CF_Account_ID:-}"
CF_Zone_ID="${CF_Zone_ID:-}"
HY2_EMAIL="${HY2_EMAIL:-}"
HY2_MASQUERADE="${HY2_MASQUERADE:-}"
HY2_SELF_SIGN_ENHANCE="${HY2_SELF_SIGN_ENHANCE:-0}"
HY2_SELF_SIGN_SNI="${HY2_SELF_SIGN_SNI:-www.bing.com}"
DRY_RUN="${DRY_RUN:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
SKIP_SERVICE_RESTART="${SKIP_SERVICE_RESTART:-0}"
SB_SNI_LIB_ONLY="${SB_SNI_LIB_ONLY:-0}"

# --- Logging Helpers ---
_hy2_info() { printf '\033[1;34m[HY2-ACME][INFO]\033[0m %s\n' "$*"; }
_hy2_ok()   { printf '\033[1;32m[HY2-ACME][OK]\033[0m %s\n' "$*"; }
_hy2_warn() { printf '\033[1;33m[HY2-ACME][WARN]\033[0m %s\n' "$*" >&2; }
_hy2_err()  { printf '\033[1;31m[HY2-ACME][ERR]\033[0m %s\n' "$*" >&2; }

# --- Utility Helpers ---
_hy2_detect_os() {
    local id="" id_like=""
    if [ -f /etc/os-release ]; then
        id=$(awk -F= '/^ID=/{gsub(/"/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null || true)
        id_like=$(awk -F= '/^ID_LIKE=/{gsub(/"/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null || true)
    fi
    case " $(printf '%s %s' "$id" "$id_like" | tr 'A-Z' 'a-z') " in
        *alpine*) echo "alpine" ;;
        *debian*|*ubuntu*) echo "debian" ;;
        *centos*|*rhel*|*fedora*|*rocky*|*almalinux*) echo "redhat" ;;
        *) echo "unknown" ;;
    esac
}

_hy2_is_valid_domain() {
    local d="${1:-}"
    [ -n "$d" ] || return 1
    [ "${#d}" -le 253 ] || return 1
    case "$d" in
        *.* ) ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$d" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$'
}

_hy2_version_ge() {
    # Compare major.minor ($1 >= $2). Returns 0 if true, 1 otherwise.
    local v1="${1:-0.0}" v2="${2:-0.0}"
    local maj1 min1 maj2 min2
    maj1=$(printf '%s' "$v1" | awk -F. '{print ($1 ~ /^[0-9]+$/ ? $1 : 0)}')
    min1=$(printf '%s' "$v1" | awk -F. '{print ($2 ~ /^[0-9]+$/ ? $2 : 0)}')
    maj2=$(printf '%s' "$v2" | awk -F. '{print ($1 ~ /^[0-9]+$/ ? $1 : 0)}')
    min2=$(printf '%s' "$v2" | awk -F. '{print ($2 ~ /^[0-9]+$/ ? $2 : 0)}')
    if [ "$maj1" -gt "$maj2" ]; then
        return 0
    elif [ "$maj1" -eq "$maj2" ] && [ "$min1" -ge "$min2" ]; then
        return 0
    fi
    return 1
}

_hy2_mktemp_in_dir() {
    local dir="${1:-/tmp}"
    mkdir -p "$dir"
    mktemp "${dir}/.hy2-acme.XXXXXX"
}

_hy2_url_encode() {
    printf '%s' "${1:-}" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's/+/%2B/g' -e 's/\//%2F/g' -e 's/=/%3D/g'
}

_hy2_prompt() {
    # Usage: _hy2_prompt <prompt_text> <var_name> [silent:0|1]
    local prompt_text="$1"
    local var_name="$2"
    local silent="${3:-0}"
    local input=""

    if [ "${NON_INTERACTIVE:-0}" = "1" ] || [ ! -r /dev/tty ]; then
        return 1
    fi

    if [ "$silent" = "1" ]; then
        printf '%s' "$prompt_text" >/dev/tty
        IFS= read -rs input </dev/tty || true
        printf '\n' >/dev/tty
    else
        printf '%s' "$prompt_text" >/dev/tty
        IFS= read -r input </dev/tty || true
    fi
    printf -v "$var_name" '%s' "$input"
    return 0
}

# ==============================================================================
# Exported Testable Functions
# ==============================================================================

# detect_singbox_acme_support [version_output_or_bin]
#
# Checks whether sing-box was built with the `with_acme` tag and parses
# `major.minor` version from `sing-box version` output.
#
# - If $1 is an executable file path, runs `"$1" version`.
# - If $1 is a non-empty string, parses it directly as `sing-box version` output.
# - If $1 is omitted, invokes `${SINGBOX_BIN:-sing-box} version`.
#
# Stdout:
#   - `<major>.<minor>` (e.g. `1.12`, `1.14`) or `unknown` when supported
#   - `unsupported` when `with_acme` tag is absent or sing-box unavailable
# Return code:
#   - 0 if native ACME is supported (`with_acme` tag present and version >= 1.11 or unknown)
#   - 1 otherwise
detect_singbox_acme_support() {
    local input="${1:-}"
    local ver_out=""
    local major_minor=""

    if [ -n "$input" ]; then
        if [ -f "$input" ] && [ -x "$input" ]; then
            ver_out=$("$input" version 2>/dev/null || true)
        else
            ver_out="$input"
        fi
    else
        if ! command -v "${SINGBOX_BIN:-sing-box}" >/dev/null 2>&1; then
            echo "unsupported"
            return 1
        fi
        ver_out=$("${SINGBOX_BIN:-sing-box}" version 2>/dev/null || true)
    fi

    if [ -z "$ver_out" ]; then
        echo "unsupported"
        return 1
    fi

    if ! printf '%s\n' "$ver_out" | grep -Eq '(^|[[:space:],:])with_acme([[:space:],]|$)'; then
        echo "unsupported"
        return 1
    fi

    major_minor=$(printf '%s\n' "$ver_out" | awk '
        match($0, /[0-9]+\.[0-9]+/) {
            print substr($0, RSTART, RLENGTH)
            exit
        }
    ')

    if [ -z "$major_minor" ]; then
        echo "unknown"
        return 0
    fi

    if ! _hy2_version_ge "$major_minor" "1.11"; then
        echo "unsupported"
        return 1
    fi

    echo "$major_minor"
    return 0
}

# patch_hy2_config_acme_files <config_file> <domain> [cert_path] [key_path] [masquerade]
#   (also supports two-path form: <config_in> <config_out> <domain> [cert_path] [key_path] [masquerade])
#
# Patches the Hysteria 2 inbound (`hy2-in` / `type == "hysteria2"`) to use file-based
# TLS certificates (e.g. from acme.sh or enhanced self-signed SAN cert), sets `server_name`,
# cleans up any previous native ACME fields, and optionally sets `masquerade`.
patch_hy2_config_acme_files() {
    local config_in="${1:-}"
    local config_out="" domain="" cert_path="" key_path="" masquerade=""
    local is_two_path=0

    case "${2:-}" in
        */*|*.json|*.tmp) is_two_path=1 ;;
        *) [ -n "${2:-}" ] && [ -e "${2:-}" ] && is_two_path=1 ;;
    esac

    if [ "$is_two_path" -eq 1 ]; then
        config_out="${2:-}"
        domain="${3:-}"
        cert_path="${4:-${SINGBOX_CERT_DIR}/fullchain.pem}"
        key_path="${5:-${SINGBOX_CERT_DIR}/privkey.pem}"
        masquerade="${6:-}"
    else
        config_out="$config_in"
        domain="${2:-}"
        cert_path="${3:-${SINGBOX_CERT_DIR}/fullchain.pem}"
        key_path="${4:-${SINGBOX_CERT_DIR}/privkey.pem}"
        masquerade="${5:-}"
    fi

    if [ -z "$config_in" ] || [ -z "$config_out" ] || [ -z "$domain" ]; then
        _hy2_err "patch_hy2_config_acme_files: missing required arguments (config_in, config_out, domain)"
        return 1
    fi
    if [ ! -f "$config_in" ]; then
        _hy2_err "patch_hy2_config_acme_files: input file not found: $config_in"
        return 1
    fi
    if ! jq -e '.inbounds[]? | select(.type == "hysteria2" or .tag == "hy2-in")' "$config_in" >/dev/null 2>&1; then
        _hy2_err "patch_hy2_config_acme_files: no hysteria2 inbound found in $config_in"
        return 1
    fi

    local out_dir tmp_file
    out_dir=$(dirname "$config_out")
    tmp_file=$(_hy2_mktemp_in_dir "$out_dir")

    if ! jq \
        --arg domain "$domain" \
        --arg cert "$cert_path" \
        --arg key "$key_path" \
        --arg masq "$masquerade" '
        .inbounds |= map(
            if (.type == "hysteria2" or .tag == "hy2-in") then
                .tls = (
                    (.tls // {})
                    | del(.acme, .certificate_provider)
                    | .enabled = true
                    | .alpn = (.alpn // ["h3"])
                    | .server_name = $domain
                    | .certificate_path = $cert
                    | .key_path = $key
                )
                | if ($masq != "") then .masquerade = $masq else . end
            else
                .
            end
        )
        | if (.certificate_providers | type) == "array" then
            .certificate_providers |= map(select(.tag != "hy2-acme"))
            | if (.certificate_providers | length) == 0 then del(.certificate_providers) else . end
          else
            .
          end
    ' "$config_in" > "$tmp_file"; then
        rm -f "$tmp_file"
        _hy2_err "patch_hy2_config_acme_files: jq transformation failed"
        return 1
    fi

    if ! jq empty "$tmp_file" >/dev/null 2>&1; then
        rm -f "$tmp_file"
        _hy2_err "patch_hy2_config_acme_files: generated JSON is invalid"
        return 1
    fi

    mv -f "$tmp_file" "$config_out"
    return 0
}

# patch_hy2_config_native_acme <config_file> <domain> <email> <cf_token> [masquerade] [data_dir] [schema_or_ver]
#   (also supports two-path form: <config_in> <config_out> <domain> <email> <cf_token> [masquerade] [data_dir] [schema_or_ver])
#
# Patches the Hysteria 2 inbound to use sing-box native ACME Cloudflare DNS-01.
# - Removes `certificate_path` / `key_path`.
# - Sets `server_name` and optionally `masquerade`.
# - Supports both:
#     * `inline` (default / sing-box 1.11-1.13 and 1.14-1.15 backward-compat): writes `.tls.acme`
#     * `provider` (when `schema_or_ver` is `provider` or `>= 1.14`): writes top-level
#       `.certificate_providers` entry (`tag: "hy2-acme"`) + `.tls.certificate_provider = "hy2-acme"`
# - Enforces `chmod 600` on `$config_out` to protect the Cloudflare API Token.
patch_hy2_config_native_acme() {
    local config_in="${1:-}"
    local config_out="" domain="" email="" cf_token="" masquerade="" data_dir="" schema_or_ver=""
    local is_two_path=0

    case "${2:-}" in
        */*|*.json|*.tmp) is_two_path=1 ;;
        *) [ -n "${2:-}" ] && [ -e "${2:-}" ] && is_two_path=1 ;;
    esac

    if [ "$is_two_path" -eq 1 ]; then
        config_out="${2:-}"
        domain="${3:-}"
        email="${4:-}"
        cf_token="${5:-}"
        masquerade="${6:-}"
        data_dir="${7:-${SINGBOX_ACME_DATA_DIR:-/var/lib/sing-box/acme}}"
        schema_or_ver="${8:-inline}"
    else
        config_out="$config_in"
        domain="${2:-}"
        email="${3:-}"
        cf_token="${4:-}"
        masquerade="${5:-}"
        data_dir="${6:-${SINGBOX_ACME_DATA_DIR:-/var/lib/sing-box/acme}}"
        schema_or_ver="${7:-inline}"
    fi

    if [ -z "$config_in" ] || [ -z "$config_out" ] || [ -z "$domain" ] || [ -z "$cf_token" ]; then
        _hy2_err "patch_hy2_config_native_acme: missing required arguments (config_in, config_out, domain, email, cf_token)"
        return 1
    fi
    if [ ! -f "$config_in" ]; then
        _hy2_err "patch_hy2_config_native_acme: input file not found: $config_in"
        return 1
    fi
    if ! jq -e '.inbounds[]? | select(.type == "hysteria2" or .tag == "hy2-in")' "$config_in" >/dev/null 2>&1; then
        _hy2_err "patch_hy2_config_native_acme: no hysteria2 inbound found in $config_in"
        return 1
    fi

    [ -n "$email" ] || email="acme@${domain}"

    local use_provider="0"
    case "$schema_or_ver" in
        provider)
            use_provider="1"
            ;;
        inline|""|unknown)
            use_provider="0"
            ;;
        *)
            if _hy2_version_ge "$schema_or_ver" "1.14"; then
                use_provider="1"
            fi
            ;;
    esac

    local out_dir tmp_file
    out_dir=$(dirname "$config_out")
    tmp_file=$(_hy2_mktemp_in_dir "$out_dir")

    if [ "$use_provider" = "1" ]; then
        if ! jq \
            --arg domain "$domain" \
            --arg email "$email" \
            --arg token "$cf_token" \
            --arg masq "$masquerade" \
            --arg datadir "$data_dir" '
            .certificate_providers = (
                ((.certificate_providers // []) | map(select(.tag != "hy2-acme")))
                + [{
                    "type": "acme",
                    "tag": "hy2-acme",
                    "domain": [$domain],
                    "email": $email,
                    "data_directory": $datadir,
                    "provider": "letsencrypt",
                    "dns01_challenge": {
                        "provider": "cloudflare",
                        "api_token": $token
                    }
                }]
            )
            | .inbounds |= map(
                if (.type == "hysteria2" or .tag == "hy2-in") then
                    .tls = (
                        (.tls // {})
                        | del(.certificate_path, .key_path, .acme)
                        | .enabled = true
                        | .alpn = (.alpn // ["h3"])
                        | .server_name = $domain
                        | .certificate_provider = "hy2-acme"
                    )
                    | if ($masq != "") then .masquerade = $masq else . end
                else
                    .
                end
            )
        ' "$config_in" > "$tmp_file"; then
            rm -f "$tmp_file"
            _hy2_err "patch_hy2_config_native_acme: jq provider transformation failed"
            return 1
        fi
    else
        if ! jq \
            --arg domain "$domain" \
            --arg email "$email" \
            --arg token "$cf_token" \
            --arg masq "$masquerade" \
            --arg datadir "$data_dir" '
            .inbounds |= map(
                if (.type == "hysteria2" or .tag == "hy2-in") then
                    .tls = (
                        (.tls // {})
                        | del(.certificate_path, .key_path, .certificate_provider)
                        | .enabled = true
                        | .alpn = (.alpn // ["h3"])
                        | .server_name = $domain
                        | .acme = {
                            "domain": [$domain],
                            "email": $email,
                            "data_directory": $datadir,
                            "dns01_challenge": {
                                "provider": "cloudflare",
                                "api_token": $token
                            }
                        }
                    )
                    | if ($masq != "") then .masquerade = $masq else . end
                else
                    .
                end
            )
            | if (.certificate_providers | type) == "array" then
                .certificate_providers |= map(select(.tag != "hy2-acme"))
                | if (.certificate_providers | length) == 0 then del(.certificate_providers) else . end
              else
                .
              end
        ' "$config_in" > "$tmp_file"; then
            rm -f "$tmp_file"
            _hy2_err "patch_hy2_config_native_acme: jq inline transformation failed"
            return 1
        fi
    fi

    if ! jq empty "$tmp_file" >/dev/null 2>&1; then
        rm -f "$tmp_file"
        _hy2_err "patch_hy2_config_native_acme: generated JSON is invalid"
        return 1
    fi

    chmod 600 "$tmp_file"
    mv -f "$tmp_file" "$config_out"
    chmod 600 "$config_out"
    return 0
}

# update_cache_kv <file> <key> <value>
#
# Idempotently updates or appends `KEY=VALUE` in a shell-sourceable cache file
# (e.g. `/etc/sing-box/.config_cache`), deduplicating any repeated entries safely.
update_cache_kv() {
    local file="${1:-}"
    local key="${2:-}"
    local value="${3:-}"

    if [ -z "$file" ] || [ -z "$key" ]; then
        _hy2_err "update_cache_kv: missing required arguments (file, key)"
        return 1
    fi
    if ! printf '%s\n' "$key" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; then
        _hy2_err "update_cache_kv: invalid key name: $key"
        return 1
    fi

    local dir formatted_val tmp_file
    dir=$(dirname "$file")
    mkdir -p "$dir"

    if [ -z "$value" ]; then
        formatted_val=""
    elif printf '%s\n' "$value" | grep -Eq '^[A-Za-z0-9._:@/+=,-]+$'; then
        formatted_val="$value"
    else
        # Single-quote escape for shell safety when value contains spaces/special chars
        formatted_val="'$(printf '%s' "$value" | sed "s/'/'\\\\''/g")'"
    fi

    if [ ! -f "$file" ]; then
        printf '%s=%s\n' "$key" "$formatted_val" > "$file"
        return 0
    fi

    tmp_file=$(_hy2_mktemp_in_dir "$dir")
    awk -v k="$key" -v v="$formatted_val" '
        BEGIN { updated = 0; prefix = k "="; plen = length(prefix) }
        substr($0, 1, plen) == prefix {
            if (!updated) {
                print prefix v
                updated = 1
            }
            next
        }
        { print }
        END {
            if (!updated) {
                print prefix v
            }
        }
    ' "$file" > "$tmp_file"

    mv -f "$tmp_file" "$file"
    return 0
}

# patch_sb_hy2_uri <sb_in> <sb_out>
#
# Idempotently patches the hardcoded HY2 URI line in `/usr/local/bin/sb`:
#   echo "hy2://${hy2_encoded}@${PUBLIC_IP}:${HY2_PORT}/?sni=www.bing.com&alpn=h3&insecure=1#hy2${node_suffix}" >> "$URI_FILE"
#
# After patching:
# - When HY2_INSECURE=0 and HY2_SNI=<domain> are set in `.config_cache`, outputs
#   `?sni=${HY2_SNI}&alpn=h3` (without `insecure=1`), and uses `${HY2_CONNECT_HOST}` if set.
# - When HY2_PIN_SHA256=<fp> is set (self-signed SAN enhanced mode), outputs
#   `?sni=${HY2_SNI}&alpn=h3&pinSHA256=${HY2_PIN_SHA256}` (without `insecure=1`).
# - When neither is set (default / unenhanced), behavior is 100% identical to upstream:
#   `hy2://...@${PUBLIC_IP}:${HY2_PORT}/?sni=www.bing.com&alpn=h3&insecure=1#hy2...`
patch_sb_hy2_uri() {
    local sb_in="${1:-}"
    local sb_out="${2:-}"

    if [ -z "$sb_in" ] || [ -z "$sb_out" ]; then
        _hy2_err "patch_sb_hy2_uri: missing required arguments (sb_in, sb_out)"
        return 1
    fi
    if [ ! -f "$sb_in" ]; then
        _hy2_err "patch_sb_hy2_uri: input file not found: $sb_in"
        return 1
    fi

    # Already patched -> strictly idempotent
    if grep -q '# \[hy2-acme-patched\]' "$sb_in" 2>/dev/null; then
        if [ "$sb_in" != "$sb_out" ]; then
            cp -f "$sb_in" "$sb_out"
            [ -x "$sb_in" ] && chmod +x "$sb_out"
        fi
        return 0
    fi

    local out_dir tmp_file was_exec=0
    out_dir=$(dirname "$sb_out")
    [ -x "$sb_in" ] && was_exec=1
    tmp_file=$(_hy2_mktemp_in_dir "$out_dir")

    awk '
        BEGIN { patched = 0 }
        !patched && /hy2:\/\// && /sni=www\.bing\.com/ && /insecure=1/ {
            match($0, /^[[:space:]]*/)
            indent = substr($0, 1, RLENGTH)
            line = $0

            # Replace @${PUBLIC_IP}: (or @${host}:) with @${_hy2_host}:
            host_var = "${PUBLIC_IP}"
            if (index(line, "@${PUBLIC_IP}:") > 0) {
                sub(/@\$\{PUBLIC_IP\}:/, "@${_hy2_host}:", line)
                host_var = "${PUBLIC_IP}"
            } else if (index(line, "@${host}:") > 0) {
                sub(/@\$\{host\}:/, "@${_hy2_host}:", line)
                host_var = "${host}"
            }

            # Replace hardcoded query string with dynamic ${_hy2_query}
            if (index(line, "sni=www.bing.com&alpn=h3&insecure=1") > 0) {
                sub(/sni=www\.bing\.com&alpn=h3&insecure=1/, "${_hy2_query}", line)
            } else {
                sub(/sni=www\.bing\.com[^"#]*/, "${_hy2_query}", line)
            }

            print indent "# [hy2-acme-patched]"
            print indent "_hy2_sni=\"${HY2_SNI:-www.bing.com}\""
            print indent "_hy2_host=\"${HY2_CONNECT_HOST:-" host_var "}\""
            print indent "_hy2_insecure=\"${HY2_INSECURE:-1}\""
            print indent "_hy2_query=\"sni=${_hy2_sni}&alpn=h3\""
            print indent "if [ -n \"${HY2_PIN_SHA256:-}\" ]; then"
            print indent "    _hy2_query=\"${_hy2_query}&pinSHA256=${HY2_PIN_SHA256}\""
            print indent "elif [ \"${_hy2_insecure}\" != \"0\" ]; then"
            print indent "    _hy2_query=\"${_hy2_query}&insecure=1\""
            print indent "fi"
            print line
            patched = 1
            next
        }
        { print }
        END {
            if (!patched) {
                exit 2
            }
        }
    ' "$sb_in" > "$tmp_file"
    local awk_rc=$?

    if [ "$awk_rc" -ne 0 ]; then
        rm -f "$tmp_file"
        _hy2_err "patch_sb_hy2_uri: target HY2 URI anchor line not found in $sb_in"
        return 1
    fi

    if ! bash -n "$tmp_file" 2>/dev/null; then
        rm -f "$tmp_file"
        _hy2_err "patch_sb_hy2_uri: patched script failed bash -n syntax check"
        return 1
    fi

    [ "$was_exec" = "1" ] && chmod +x "$tmp_file"
    mv -f "$tmp_file" "$sb_out"
    return 0
}

# ==============================================================================
# Internal Operational Helpers
# ==============================================================================

_hy2_check_dependencies() {
    local need_curl="${1:-0}"
    local missing=""
    command -v jq >/dev/null 2>&1 || missing="${missing} jq"
    command -v openssl >/dev/null 2>&1 || missing="${missing} openssl"
    if [ "$need_curl" = "1" ]; then
        if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
            missing="${missing} curl/wget"
        fi
    fi
    if [ -n "$missing" ]; then
        _hy2_err "缺少依赖命令:${missing}，请先安装后重试。"
        return 1
    fi
    return 0
}

_hy2_validate_singbox_config() {
    local cfg="$1"
    if ! jq empty "$cfg" >/dev/null 2>&1; then
        _hy2_err "JSON 语法校验失败: $cfg"
        return 1
    fi
    if command -v "${SINGBOX_BIN:-sing-box}" >/dev/null 2>&1; then
        local check_out=""
        if ! check_out=$("${SINGBOX_BIN:-sing-box}" check -c "$cfg" 2>&1); then
            _hy2_err "sing-box check 校验失败:"
            printf '%s\n' "$check_out" >&2
            return 1
        fi
        _hy2_ok "sing-box check 配置校验通过"
    else
        _hy2_warn "未检测到 ${SINGBOX_BIN:-sing-box} 二进制，仅完成 JSON 语法校验"
    fi
    return 0
}

_hy2_restart_service() {
    if [ "${SKIP_SERVICE_RESTART:-0}" = "1" ] || [ "${DRY_RUN:-0}" = "1" ]; then
        _hy2_info "跳过 sing-box 服务重启 (DRY_RUN=${DRY_RUN}, SKIP_SERVICE_RESTART=${SKIP_SERVICE_RESTART})"
        return 0
    fi

    local os
    os=$(_hy2_detect_os)
    _hy2_info "正在重启 sing-box 服务 (OS=$os)..."
    if [ "$os" = "alpine" ]; then
        if command -v rc-service >/dev/null 2>&1; then
            rc-service sing-box restart
        else
            _hy2_warn "未找到 rc-service，请手动重启 sing-box"
            return 0
        fi
    else
        if command -v systemctl >/dev/null 2>&1; then
            systemctl restart sing-box
        else
            _hy2_warn "未找到 systemctl，请手动重启 sing-box"
            return 0
        fi
    fi
    _hy2_ok "sing-box 服务已重启"
}

_hy2_check_tuic_shared_cert() {
    local tuic_enabled="false"
    if [ -f "$SINGBOX_PROTOCOLS" ]; then
        if grep -Eq '^[[:space:]]*ENABLE_TUIC=true' "$SINGBOX_PROTOCOLS" 2>/dev/null; then
            tuic_enabled="true"
        fi
    fi
    if [ "$tuic_enabled" != "true" ] && [ -f "$SINGBOX_CONFIG" ]; then
        if jq -e '.inbounds[]? | select(.type == "tuic")' "$SINGBOX_CONFIG" >/dev/null 2>&1; then
            tuic_enabled="true"
        fi
    fi

    if [ "$tuic_enabled" = "true" ]; then
        _hy2_warn "检测到节点同时启用了 TUIC 协议！"
        _hy2_warn "上游脚本默认让 HY2 与 TUIC 共用证书目录: ${SINGBOX_CERT_DIR}/{fullchain.pem,privkey.pem}"
        _hy2_warn "  - 若使用 native ACME：HY2 将改用独立 ACME 状态，不影响 TUIC 现有证书。"
        _hy2_warn "  - 若使用 acme.sh 文件模式：将覆盖上述路径（TUIC 客户端需留意证书变化，或同步调整 TUIC SNI）。"
    fi
}

_hy2_check_alpine_crond() {
    local os
    os=$(_hy2_detect_os)
    [ "$os" = "alpine" ] || return 0

    local crond_running=0
    if command -v rc-service >/dev/null 2>&1 && rc-service crond status >/dev/null 2>&1; then
        crond_running=1
    elif pgrep -x crond >/dev/null 2>&1; then
        crond_running=1
    fi

    if [ "$crond_running" -eq 0 ]; then
        _hy2_warn "Alpine 环境未检测到 crond 运行！acme.sh 证书到期后将无法自动续期。"
        _hy2_warn "请执行以下命令开启定时任务守护进程："
        _hy2_warn "  rc-update add crond default && rc-service crond start"
    else
        _hy2_ok "Alpine crond 正在运行，acme.sh 自动续期定时任务可正常工作"
    fi
}

_hy2_print_redacted_diff() {
    local orig="$1"
    local patched="$2"
    local secret="${3:-}"
    local diff_out=""

    diff_out=$(diff -u "$orig" "$patched" 2>/dev/null || true)
    if [ -n "$secret" ]; then
        diff_out=$(printf '%s\n' "$diff_out" | awk -v s="$secret" '{
            while ((idx = index($0, s)) > 0) {
                $0 = substr($0, 1, idx - 1) "***REDACTED***" substr($0, idx + length(s))
            }
            print
        }')
    fi
    printf '%s\n' "$diff_out"
}

_hy2_issue_cert_with_acmesh() {
    local domain="$1"
    local email="$2"
    local cert_file="$3"
    local key_file="$4"
    local os reload_cmd acme_home acme_bin

    os=$(_hy2_detect_os)
    if [ "$os" = "alpine" ]; then
        reload_cmd="rc-service sing-box restart"
    else
        reload_cmd="systemctl restart sing-box"
    fi

    acme_home="${ACME_HOME:-${HOME}/.acme.sh}"
    acme_bin="${acme_home}/acme.sh"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        _hy2_info "[DRY_RUN] 将使用 acme.sh (Cloudflare DNS-01 + Let's Encrypt ECC) 签发证书:"
        _hy2_info "  域名: $domain | 邮箱: $email"
        _hy2_info "  证书安装路径: $cert_file & $key_file"
        _hy2_info "  自动续期重载命令: $reload_cmd"
        return 0
    fi

    if [ ! -x "$acme_bin" ]; then
        _hy2_info "未检测到 acme.sh，正在自动安装..."
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL https://get.acme.sh | sh -s "email=${email}"
        elif command -v wget >/dev/null 2>&1; then
            wget -qO- https://get.acme.sh | sh -s "email=${email}"
        else
            _hy2_err "curl 与 wget 均不可用，无法安装 acme.sh"
            return 1
        fi
    fi

    if [ ! -x "$acme_bin" ]; then
        _hy2_err "acme.sh 安装后仍未找到可执行文件: $acme_bin"
        return 1
    fi

    export CF_Token
    [ -n "${CF_Account_ID:-}" ] && export CF_Account_ID
    [ -n "${CF_Zone_ID:-}" ] && export CF_Zone_ID

    _hy2_info "正在通过 Cloudflare DNS-01 签发 ECC 证书 (Let's Encrypt): $domain ..."
    local issue_rc=0
    "$acme_bin" --issue --dns dns_cf --server letsencrypt --keylength ec-256 -d "$domain" || issue_rc=$?
    # acme.sh returns 2 when certificate already exists and is still valid (skip renew)
    if [ "$issue_rc" -ne 0 ] && [ "$issue_rc" -ne 2 ]; then
        _hy2_err "acme.sh 证书签发失败 (退出码: $issue_rc)，请核对 CF_Token 权限 (Zone:Read + DNS:Edit) 与域名解析。"
        return 1
    fi

    mkdir -p "$(dirname "$cert_file")" "$(dirname "$key_file")"
    _hy2_info "正在安装证书并配置自动续期 reloadcmd: $reload_cmd"
    "$acme_bin" --install-cert -d "$domain" --ecc \
        --fullchain-file "$cert_file" \
        --key-file "$key_file" \
        --reloadcmd "$reload_cmd"

    chmod 644 "$cert_file"
    chmod 600 "$key_file"
    _hy2_ok "证书已安装到: $cert_file & $key_file"
    _hy2_check_alpine_crond
    return 0
}

_hy2_generate_self_signed_san_cert() {
    local sni="$1"
    local cert_file="$2"
    local key_file="$3"
    local tmp_key tmp_cert tmp_ext

    mkdir -p "$(dirname "$cert_file")" "$(dirname "$key_file")"
    tmp_key=$(_hy2_mktemp_in_dir "$(dirname "$key_file")")
    tmp_cert=$(_hy2_mktemp_in_dir "$(dirname "$cert_file")")

    if ! openssl ecparam -name prime256v1 -genkey -noout -out "$tmp_key" 2>/dev/null; then
        rm -f "$tmp_key" "$tmp_cert"
        _hy2_err "生成 ECDSA P-256 私钥失败"
        return 1
    fi

    # Prefer -addext (OpenSSL 1.1.1+ / 3.x), fallback to minimal openssl config file
    if ! openssl req -new -x509 -sha256 -key "$tmp_key" -out "$tmp_cert" -days 3650 \
        -subj "/CN=${sni}" \
        -addext "subjectAltName=DNS:${sni}" \
        -addext "basicConstraints=CA:FALSE" \
        -addext "keyUsage=digitalSignature,keyEncipherment" \
        -addext "extendedKeyUsage=serverAuth" 2>/dev/null; then
        tmp_ext=$(_hy2_mktemp_in_dir "$(dirname "$cert_file")")
        cat > "$tmp_ext" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_ext
prompt = no
[dn]
CN = ${sni}
[v3_ext]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:${sni}
EOF
        if ! openssl req -new -x509 -sha256 -key "$tmp_key" -out "$tmp_cert" -days 3650 -config "$tmp_ext" 2>/dev/null; then
            rm -f "$tmp_key" "$tmp_cert" "$tmp_ext"
            _hy2_err "生成带 SAN 扩展的自签证书失败"
            return 1
        fi
        rm -f "$tmp_ext"
    fi

    chmod 600 "$tmp_key"
    chmod 644 "$tmp_cert"
    mv -f "$tmp_key" "$key_file"
    mv -f "$tmp_cert" "$cert_file"
    return 0
}

_hy2_print_summary_uri() {
    local host="$1"
    local sni="$2"
    local pin_hex="${3:-}"
    local port psk psk_enc query

    port=$(jq -r '.inbounds[]? | select(.type == "hysteria2" or .tag == "hy2-in") | .listen_port // empty' "$SINGBOX_CONFIG" | head -n1)
    psk=$(jq -r '.inbounds[]? | select(.type == "hysteria2" or .tag == "hy2-in") | .users[0].password // empty' "$SINGBOX_CONFIG" | head -n1)
    [ -n "$port" ] && [ -n "$psk" ] || return 0

    psk_enc=$(_hy2_url_encode "$psk")
    query="sni=${sni}&alpn=h3"
    if [ -n "$pin_hex" ]; then
        query="${query}&pinSHA256=${pin_hex}"
    fi

    echo ""
    _hy2_ok "新版 Hysteria 2 客户端链接（已告别 insecure=1）："
    echo "  hy2://${psk_enc}@${host}:${port}/?${query}#hy2"
    echo ""
}

_hy2_apply_with_rollback() {
    # Usage: _hy2_apply_with_rollback <patched_tmp_file> [mode_600:0|1]
    local staged="$1"
    local protect_mode="${2:-0}"
    local ts backup_file

    ts=$(date +%Y%m%d%H%M%S)
    backup_file="${SINGBOX_CONFIG}.bak.${ts}"
    cp -p "$SINGBOX_CONFIG" "$backup_file"
    _hy2_info "已备份原配置: $backup_file"

    if [ "$protect_mode" = "1" ]; then
        chmod 600 "$staged"
    fi
    mv -f "$staged" "$SINGBOX_CONFIG"
    if [ "$protect_mode" = "1" ]; then
        chmod 600 "$SINGBOX_CONFIG"
    fi

    if ! _hy2_validate_singbox_config "$SINGBOX_CONFIG"; then
        _hy2_warn "配置校验未通过，正在自动回滚到备份: $backup_file"
        cp -p "$backup_file" "$SINGBOX_CONFIG"
        return 1
    fi

    return 0
}

_hy2_patch_sb_and_cache() {
    local sni="$1"
    local connect_host="$2"
    local insecure="$3"
    local pin_sha256="${4:-}"

    update_cache_kv "$SINGBOX_CACHE" "HY2_SNI" "$sni"
    update_cache_kv "$SINGBOX_CACHE" "HY2_INSECURE" "$insecure"
    update_cache_kv "$SINGBOX_CACHE" "HY2_CONNECT_HOST" "$connect_host"
    update_cache_kv "$SINGBOX_CACHE" "HY2_PIN_SHA256" "$pin_sha256"
    _hy2_ok "已更新缓存配置: $SINGBOX_CACHE (HY2_SNI=${sni}, HY2_INSECURE=${insecure})"

    if [ -f "$SINGBOX_SB_BIN" ]; then
        if ! grep -q '# \[hy2-acme-patched\]' "$SINGBOX_SB_BIN" 2>/dev/null; then
            local ts
            ts=$(date +%Y%m%d%H%M%S)
            cp -p "$SINGBOX_SB_BIN" "${SINGBOX_SB_BIN}.bak.${ts}"
        fi
        if patch_sb_hy2_uri "$SINGBOX_SB_BIN" "$SINGBOX_SB_BIN"; then
            _hy2_ok "已修补管理面板脚本: $SINGBOX_SB_BIN（运行 sb 将输出真实证书/指纹链接）"
        else
            _hy2_warn "未能自动修补 $SINGBOX_SB_BIN（可能上游格式已变更），不影响 sing-box 运行"
        fi
    else
        _hy2_info "未找到 $SINGBOX_SB_BIN，跳过管理面板修补"
    fi
}

_hy2_usage() {
    cat <<'EOF'
用法: hooks/hy2-acme.sh [选项]

Hysteria 2 真实证书后置增强 Hook（支持 sing-box 原生 ACME 与 acme.sh 双引擎，以及无域名 SAN+pinSHA256 模式）

选项:
  --domain <fqdn>          独立 HY2 域名（如 hy2-jp1.example.com，切勿与 Reality SNI 混用）
  --engine <auto|native|acme.sh>
                           证书引擎（默认: auto）
  --email <email>          ACME 注册邮箱（默认: acme@<domain>）
  --masquerade <url>       HY2 主动探测回落伪装站点（如 https://www.wikipedia.org）
  --self-sign              启用无域名 NAT 机自签增强模式（生成带 SAN 的 ECDSA 证书并输出 pinSHA256）
  --self-sign-sni <fqdn>   自签增强模式的 SAN 域名（默认: www.bing.com）
  --dry-run                仅预览配置 diff 与命令，不修改系统文件、不重启服务
  --non-interactive        非交互模式（缺少必填变量直接报错退出）
  -h, --help               显示此帮助信息

常用环境变量:
  HY2_DOMAIN, HY2_CERT_ENGINE, CF_Token, CF_Account_ID, CF_Zone_ID,
  HY2_EMAIL, HY2_MASQUERADE, HY2_SELF_SIGN_ENHANCE, DRY_RUN, NON_INTERACTIVE,
  SINGBOX_CONFIG, SINGBOX_PROTOCOLS, SINGBOX_CACHE, SINGBOX_SB_BIN, SINGBOX_CERT_DIR
EOF
}

_hy2_parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --domain)
                HY2_DOMAIN="${2:-}"; shift 2 ;;
            --engine)
                HY2_CERT_ENGINE="${2:-auto}"; shift 2 ;;
            --email)
                HY2_EMAIL="${2:-}"; shift 2 ;;
            --masquerade)
                HY2_MASQUERADE="${2:-}"; shift 2 ;;
            --self-sign)
                HY2_SELF_SIGN_ENHANCE="1"; shift ;;
            --self-sign-sni)
                HY2_SELF_SIGN_SNI="${2:-www.bing.com}"; shift 2 ;;
            --dry-run)
                DRY_RUN="1"; shift ;;
            --non-interactive)
                NON_INTERACTIVE="1"; shift ;;
            -h|--help)
                _hy2_usage
                exit 0 ;;
            *)
                _hy2_err "未知参数: $1（使用 --help 查看用法）"
                return 1 ;;
        esac
    done
}

# ==============================================================================
# Main Entrypoint
# ==============================================================================
main() {
    _hy2_parse_args "$@" || return 1
    _hy2_check_dependencies 0 || return 1

    if [ ! -f "$SINGBOX_CONFIG" ]; then
        _hy2_err "未找到 sing-box 配置文件: $SINGBOX_CONFIG"
        return 1
    fi

    if ! jq -e '.inbounds[]? | select(.type == "hysteria2" or .tag == "hy2-in")' "$SINGBOX_CONFIG" >/dev/null 2>&1; then
        _hy2_info "当前配置中未启用 Hysteria 2 入站，跳过 HY2 证书增强。"
        return 0
    fi

    _hy2_check_tuic_shared_cert

    # --------------------------------------------------------------------------
    # Branch 1: Self-Signed SAN + pinSHA256 Enhancement (for domain-less NAT VPS)
    # --------------------------------------------------------------------------
    if [ "${HY2_SELF_SIGN_ENHANCE:-0}" = "1" ]; then
        local sni="${HY2_SELF_SIGN_SNI}"
        if [ -n "${HY2_DOMAIN:-}" ] && [ "$sni" = "www.bing.com" ]; then
            sni="$HY2_DOMAIN"
        fi
        if [ "${NON_INTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ]; then
            local input_sni=""
            _hy2_prompt "请输入自签证书 SAN 域名 [默认: ${sni}]: " input_sni 0 || true
            [ -n "$input_sni" ] && sni="$input_sni"
            if [ -z "${HY2_MASQUERADE:-}" ]; then
                local input_masq=""
                _hy2_prompt "可选：输入 HY2 masquerade 回落伪装 URL（如 https://www.wikipedia.org，回车跳过）: " input_masq 0 || true
                [ -n "$input_masq" ] && HY2_MASQUERADE="$input_masq"
            fi
        fi

        if ! _hy2_is_valid_domain "$sni"; then
            _hy2_err "无效的自签 SAN 域名: $sni"
            return 1
        fi

        local cert_file="${SINGBOX_CERT_DIR}/fullchain.pem"
        local key_file="${SINGBOX_CERT_DIR}/privkey.pem"
        local staged_cfg
        staged_cfg=$(_hy2_mktemp_in_dir "$(dirname "$SINGBOX_CONFIG")")

        patch_hy2_config_acme_files "$SINGBOX_CONFIG" "$staged_cfg" "$sni" "$cert_file" "$key_file" "$HY2_MASQUERADE" || {
            rm -f "$staged_cfg"
            return 1
        }

        if [ "${DRY_RUN:-0}" = "1" ]; then
            _hy2_info "[DRY_RUN] 将重新签发带 SAN (DNS:${sni}) 的 ECDSA P-256 自签证书并计算 pinSHA256"
            _hy2_info "[DRY_RUN] config.json 变更预览:"
            _hy2_print_redacted_diff "$SINGBOX_CONFIG" "$staged_cfg"
            rm -f "$staged_cfg"
            return 0
        fi

        _hy2_info "正在签发带 subjectAltName=DNS:${sni} 的 ECDSA P-256 自签证书..."
        _hy2_generate_self_signed_san_cert "$sni" "$cert_file" "$key_file" || {
            rm -f "$staged_cfg"
            return 1
        }

        local fp_colon fp_hex
        fp_colon=$(openssl x509 -noout -fingerprint -sha256 -in "$cert_file" | sed 's/^.*=//')
        fp_hex=$(printf '%s' "$fp_colon" | tr -d ':' | tr 'A-F' 'a-f')
        _hy2_ok "已生成带 SAN 自签证书:"
        _hy2_info "  pinSHA256 (URI 小写 Hex): $fp_hex"
        _hy2_info "  SHA256 Fingerprint (冒号): $fp_colon"

        _hy2_apply_with_rollback "$staged_cfg" 0 || return 1
        _hy2_patch_sb_and_cache "$sni" "" "0" "$fp_hex"
        _hy2_restart_service

        local display_host="YOUR_SERVER_IP"
        if [ -f "$SINGBOX_CACHE" ]; then
            local cached_ip=""
            cached_ip=$(awk -F= '/^CUSTOM_IP=/{print $2; exit}' "$SINGBOX_CACHE" 2>/dev/null || true)
            [ -n "$cached_ip" ] && display_host="$cached_ip"
        fi
        _hy2_print_summary_uri "$display_host" "$sni" "$fp_hex"
        return 0
    fi

    # --------------------------------------------------------------------------
    # Branch 2: Real ACME Certificate via Cloudflare DNS-01 (native / acme.sh)
    # --------------------------------------------------------------------------
    if [ -z "${HY2_DOMAIN:-}" ]; then
        if ! _hy2_prompt "请输入 Hysteria 2 专属独立域名（如 hy2-jp1.example.com，切勿与 Reality SNI 混用）: " HY2_DOMAIN 0; then
            _hy2_err "非交互模式下必须设置 HY2_DOMAIN（或设置 HY2_SELF_SIGN_ENHANCE=1 启用无域名自签增强）"
            return 1
        fi
    fi

    if ! _hy2_is_valid_domain "$HY2_DOMAIN"; then
        _hy2_err "无效的域名格式: $HY2_DOMAIN"
        return 1
    fi

    if [ -z "${HY2_EMAIL:-}" ]; then
        local default_email="acme@${HY2_DOMAIN}"
        if [ "${NON_INTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ]; then
            local input_email=""
            _hy2_prompt "请输入 ACME 注册邮箱 [默认: ${default_email}]: " input_email 0 || true
            HY2_EMAIL="${input_email:-$default_email}"
        else
            HY2_EMAIL="$default_email"
        fi
    fi

    if [ -z "${CF_Token:-}" ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            _hy2_warn "[DRY_RUN] 未提供 CF_Token，预览模式使用占位符（不执行实际签发）"
            CF_Token="DRY_RUN_CF_TOKEN_PLACEHOLDER"
        elif ! _hy2_prompt "请输入 Cloudflare API Token（仅需 Zone:Read + DNS:Edit，输入隐藏）: " CF_Token 1; then
            _hy2_err "非交互模式下必须提供环境变量 CF_Token"
            return 1
        fi
    fi

    if [ -z "${CF_Token:-}" ]; then
        _hy2_err "CF_Token 不能为空"
        return 1
    fi

    if [ -z "${HY2_MASQUERADE:-}" ] && [ "${NON_INTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ]; then
        local input_masq=""
        _hy2_prompt "可选：输入 HY2 masquerade 伪装站点 URL（如 https://www.wikipedia.org，回车跳过）: " input_masq 0 || true
        [ -n "$input_masq" ] && HY2_MASQUERADE="$input_masq"
    fi

    # Resolve certificate engine
    local sb_ver="" engine="$HY2_CERT_ENGINE"
    sb_ver=$(detect_singbox_acme_support || true)

    case "$engine" in
        auto)
            if [ "$sb_ver" != "unsupported" ] && [ -n "$sb_ver" ]; then
                engine="native"
                _hy2_info "检测到 sing-box 支持原生 ACME (版本: ${sb_ver})，自动选用引擎: native"
            else
                engine="acme.sh"
                _hy2_info "未检测到 sing-box 原生 with_acme 支持，自动回退引擎: acme.sh"
            fi
            ;;
        native)
            if [ "$sb_ver" = "unsupported" ] || [ -z "$sb_ver" ]; then
                _hy2_err "当前 sing-box 不支持原生 ACME（缺少 with_acme 编译标签或版本 < 1.11），请改用 HY2_CERT_ENGINE=acme.sh"
                return 1
            fi
            ;;
        acme.sh)
            _hy2_info "按指定使用引擎: acme.sh（CF_Token 隔离存储在 ~/.acme.sh/account.conf）"
            ;;
        *)
            _hy2_err "不支持的 HY2_CERT_ENGINE: $engine（可选: auto | native | acme.sh）"
            return 1
            ;;
    esac

    local staged_cfg
    staged_cfg=$(_hy2_mktemp_in_dir "$(dirname "$SINGBOX_CONFIG")")

    if [ "$engine" = "native" ]; then
        local schema_choice="inline"
        if [ "$sb_ver" != "unknown" ] && _hy2_version_ge "$sb_ver" "1.14"; then
            # Try canonical 1.14+ certificate_providers schema first; fallback to inline if sing-box check rejects it
            patch_hy2_config_native_acme \
                "$SINGBOX_CONFIG" "$staged_cfg" "$HY2_DOMAIN" "$HY2_EMAIL" "$CF_Token" \
                "$HY2_MASQUERADE" "$SINGBOX_ACME_DATA_DIR" "provider" || {
                rm -f "$staged_cfg"
                return 1
            }
            if command -v "${SINGBOX_BIN:-sing-box}" >/dev/null 2>&1; then
                if ! "${SINGBOX_BIN:-sing-box}" check -c "$staged_cfg" >/dev/null 2>&1; then
                    _hy2_warn "sing-box ${sb_ver} 未通过 certificate_providers 校验，自动回退到内联 tls.acme 兼容格式"
                    schema_choice="inline"
                    patch_hy2_config_native_acme \
                        "$SINGBOX_CONFIG" "$staged_cfg" "$HY2_DOMAIN" "$HY2_EMAIL" "$CF_Token" \
                        "$HY2_MASQUERADE" "$SINGBOX_ACME_DATA_DIR" "inline" || {
                        rm -f "$staged_cfg"
                        return 1
                    }
                else
                    schema_choice="provider"
                fi
            else
                schema_choice="provider"
            fi
        else
            patch_hy2_config_native_acme \
                "$SINGBOX_CONFIG" "$staged_cfg" "$HY2_DOMAIN" "$HY2_EMAIL" "$CF_Token" \
                "$HY2_MASQUERADE" "$SINGBOX_ACME_DATA_DIR" "inline" || {
                rm -f "$staged_cfg"
                return 1
            }
        fi

        if [ "${DRY_RUN:-0}" = "1" ]; then
            _hy2_info "[DRY_RUN] 引擎=native (schema=${schema_choice})，config.json 变更预览（Token 已脱敏）:"
            _hy2_print_redacted_diff "$SINGBOX_CONFIG" "$staged_cfg" "$CF_Token"
            _hy2_validate_singbox_config "$staged_cfg" || true
            rm -f "$staged_cfg"
            return 0
        fi

        mkdir -p "$SINGBOX_ACME_DATA_DIR"
        chmod 700 "$SINGBOX_ACME_DATA_DIR"

        _hy2_apply_with_rollback "$staged_cfg" 1 || return 1
        _hy2_ok "已写入 sing-box 原生 ACME 配置并设置 chmod 600 保护密钥: $SINGBOX_CONFIG"
    else
        _hy2_check_dependencies 1 || {
            rm -f "$staged_cfg"
            return 1
        }
        local cert_file="${SINGBOX_CERT_DIR}/fullchain.pem"
        local key_file="${SINGBOX_CERT_DIR}/privkey.pem"

        _hy2_issue_cert_with_acmesh "$HY2_DOMAIN" "$HY2_EMAIL" "$cert_file" "$key_file" || {
            rm -f "$staged_cfg"
            return 1
        }

        patch_hy2_config_acme_files \
            "$SINGBOX_CONFIG" "$staged_cfg" "$HY2_DOMAIN" "$cert_file" "$key_file" "$HY2_MASQUERADE" || {
            rm -f "$staged_cfg"
            return 1
        }

        if [ "${DRY_RUN:-0}" = "1" ]; then
            _hy2_info "[DRY_RUN] 引擎=acme.sh，config.json 变更预览:"
            _hy2_print_redacted_diff "$SINGBOX_CONFIG" "$staged_cfg"
            rm -f "$staged_cfg"
            return 0
        fi

        _hy2_apply_with_rollback "$staged_cfg" 0 || return 1
    fi

    _hy2_patch_sb_and_cache "$HY2_DOMAIN" "$HY2_DOMAIN" "0" ""
    _hy2_restart_service

    _hy2_print_summary_uri "$HY2_DOMAIN" "$HY2_DOMAIN" ""
    _hy2_warn "DNS 提醒：请确保 ${HY2_DOMAIN} 的 A/AAAA 记录已指向本机公网 IP，且 Cloudflare 代理开关保持关闭（仅 DNS / 灰云），否则 QUIC/UDP 流量无法直达！"
    return 0
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ] && [ "${SB_SNI_LIB_ONLY:-0}" != "1" ]; then
    set -euo pipefail
    main "$@"
fi
