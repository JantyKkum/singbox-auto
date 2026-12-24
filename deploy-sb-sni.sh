#!/bin/sh
# SB_SNI_SCRIPT_MARKER: deploy-sb-sni.sh
# ==============================================================================
# deploy-sb-sni.sh - Single-file VPS SNI Optimizer & Non-invasive Upstream Wrapper
# Supports: Alpine (BusyBox / OpenRC), Debian, Ubuntu, RedHat/CentOS/Rocky/Alma
# Modes:    yyds (default) | fscarmen | none (--only-sni) | --dry-run
# ==============================================================================

# === POSIX_BOOTSTRAP_BEGIN ===
if [ -z "${BASH_VERSION:-}" ] && [ "${SB_SNI_LIB_ONLY:-0}" != "1" ]; then
    if ! command -v bash >/dev/null 2>&1; then
        if [ "$(id -u)" -ne 0 ]; then
            printf '[ERROR] bash is required and not installed. Please run as root or install: bash curl openssl jq ca-certificates\n' >&2
            exit 1
        fi
        printf '[INFO] POSIX sh bootstrap: installing minimal dependencies (bash curl openssl jq ca-certificates)...\n' >&2
        if command -v apk >/dev/null 2>&1; then
            apk add --no-cache bash curl openssl jq ca-certificates >/dev/null
        elif command -v apt-get >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bash curl openssl jq ca-certificates >/dev/null
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q bash curl openssl jq ca-certificates >/dev/null
        elif command -v yum >/dev/null 2>&1; then
            yum install -y -q bash curl openssl jq ca-certificates >/dev/null
        else
            printf '[ERROR] Unsupported OS/package manager. Install bash curl openssl jq ca-certificates manually.\n' >&2
            exit 1
        fi
    fi

    # Local / file execution: re-enter directly with bash
    if [ -f "$0" ] && [ -r "$0" ] && grep -q 'SB_SNI_SCRIPT_MARKER' "$0" 2>/dev/null; then
        exec bash "$0" "$@"
    fi

    # Piped execution (e.g. curl -fsSL <url> | sh or wget -qO- <url> | sh)
    _sb_self_url="${DEPLOY_SCRIPT_URL:-${SELF_URL:-}}"
    if [ -n "$_sb_self_url" ]; then
        _sb_boot_tmp="$(mktemp /tmp/deploy-sb-sni.XXXXXX 2>/dev/null || printf '/tmp/deploy-sb-sni.%s.sh' "$$")"
        if [ -n "${GH_PROXY:-}" ]; then
            case "$_sb_self_url" in
                https://raw.githubusercontent.com/*|https://github.com/*)
                    _sb_self_url="${GH_PROXY%/}/$_sb_self_url"
                    ;;
            esac
        fi
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --retry 2 --retry-delay 1 "$_sb_self_url" -o "$_sb_boot_tmp"
        elif command -v wget >/dev/null 2>&1; then
            wget -qO "$_sb_boot_tmp" "$_sb_self_url"
        else
            rm -f "$_sb_boot_tmp"
            printf '[ERROR] Neither curl nor wget is available to fetch %s\n' "$_sb_self_url" >&2
            exit 1
        fi
        if [ -s "$_sb_boot_tmp" ]; then
            chmod +x "$_sb_boot_tmp" 2>/dev/null || true
            _SB_SELF_CLEANUP_FILE="$_sb_boot_tmp"
            export _SB_SELF_CLEANUP_FILE
            exec bash "$_sb_boot_tmp" "$@"
        fi
        rm -f "$_sb_boot_tmp"
    fi

    # Piped without DEPLOY_SCRIPT_URL: bash & deps are now installed for upstream scripts,
    # and the body below is POSIX-sh safe, so continue seamlessly without losing buffered stdin.
fi
# === POSIX_BOOTSTRAP_END ===
# SB_SNI_MAIN_BODY_BEGIN

# ==============================================================================
# Global Defaults & Configuration
# ==============================================================================
UPSTREAM_ADAPTER="${UPSTREAM_ADAPTER:-yyds}"
ONLY_SNI="${ONLY_SNI:-0}"
DRY_RUN="${DRY_RUN:-0}"
REGION="${REGION:-}"
SNI_POOL_URL="${SNI_POOL_URL:-}"
SNI_FALLBACK_ONLY="${SNI_FALLBACK_ONLY:-0}"
MAX_JOBS="${MAX_JOBS:-5}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-5}"
CANDIDATE_LIMIT="${CANDIDATE_LIMIT:-20}"
TOP_N="${TOP_N:-5}"
STRICT_NO_CF="${STRICT_NO_CF:-0}"
UPSTREAM_URL="${UPSTREAM_URL:-}"
GH_PROXY="${GH_PROXY:-}"
SCAN_SUBNET="${SCAN_SUBNET:-0}"
HY2_ACME="${HY2_ACME:-ask}"
HY2_HOOK_URL="${HY2_HOOK_URL:-}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
SINGBOX_CONFIG="${SINGBOX_CONFIG:-/etc/sing-box/config.json}"
SINGBOX_PROTOCOLS="${SINGBOX_PROTOCOLS:-/etc/sing-box/.protocols}"
SINGBOX_CACHE="${SINGBOX_CACHE:-/etc/sing-box/.config_cache}"
SB_SNI_LIB_ONLY="${SB_SNI_LIB_ONLY:-0}"

DEFAULT_YYDS_URL="https://raw.githubusercontent.com/caigouzi121380/singbox-deploy/main/install-singbox-yyds.sh"
DEFAULT_FSCARMEN_URL="https://raw.githubusercontent.com/fscarmen/sing-box/main/sing-box.sh"

WORK_DIR=""
TIMEOUT_STYLE="none"
OPENSSL_HAS_MLKEM=0
OPENSSL_HAS_GROUPS=0
OPENSSL_HAS_VERIFY_HOST=0
OPENSSL_HAS_VERIFY_ERR=0
CURL_HAS_HTTP2=0
CURL_HAS_TLS13=0
CURL_HAS_CURVES=0
HAS_IPV4=1
HAS_IPV6=0
IP_FAMILY_FLAG="-4"
LOADED_BLACKLIST_FILE=""
SCRIPT_DIR=""

# ==============================================================================
# Logging Helpers
# ==============================================================================
_is_tty() {
    [ -t 1 ]
}

log_info() {
    if _is_tty; then
        printf '\033[1;34m[INFO]\033[0m %s\n' "$*"
    else
        printf '[INFO] %s\n' "$*"
    fi
}

log_ok() {
    if _is_tty; then
        printf '\033[1;32m[OK]\033[0m %s\n' "$*"
    else
        printf '[OK] %s\n' "$*"
    fi
}

log_warn() {
    if _is_tty; then
        printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2
    else
        printf '[WARN] %s\n' "$*" >&2
    fi
}

log_err() {
    if _is_tty; then
        printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2
    else
        printf '[ERROR] %s\n' "$*" >&2
    fi
}

# ==============================================================================
# Embedded Fallback SNI Pool JSON (Synchronized via scripts/sync-embedded-pool.sh)
# ==============================================================================
emit_embedded_pool_json() {
    # === EMBEDDED_POOL_BEGIN ===
    cat <<'__EMBEDDED_SNI_POOL_JSON__'
{
  "schema_version": 1,
  "generated_at": "2026-12-24T00:00:00Z",
  "ttl_hours": 72,
  "probe_meta": {"source":"embedded-seed","per_region_limit":9},
  "blacklist": ["addons.mozilla.org","www.mozilla.org","mozilla.org","www.ua.edu","www.lovelive-anime.jp","www.speedtest.net","gateway.icloud.com","itunes.apple.com","swdist.apple.com","swcdn.apple.com","updates.cdn-apple.com","mensura.cdn-apple.com","osxapps.itunes.apple.com","aod.itunes.apple.com","apps.apple.com","learn.microsoft.com","www.bing.com","www.yahoo.com","aws.amazon.com","s0.awsstatic.com","d1.awsstatic.com","dl.google.com","fonts.googleapis.com","www.google-analytics.com","www.googletagmanager.com","cdn.jsdelivr.net","cdnjs.cloudflare.com","www.datadoghq.com","www.shopify.com","www.logitech.com","www.cisco.com","www.dell.com","www.hp.com","www.asus.com","www.lenovo.com","www.coursera.org","www.udemy.com","www.wikipedia.org","*.apple.com","*.icloud.com","*.cdn-apple.com","*.mzstatic.com","*.microsoft.com","*.bing.com","*.msn.com","*.live.com","*.office.com","*.office365.com","*.windows.com","*.windowsupdate.com","*.azure.com","*.azureedge.net","*.google.com","*.googleapis.com","*.gstatic.com","*.googlevideo.com","*.youtube.com","*.yahoo.com","*.amazon.com","*.amazonaws.com","*.awsstatic.com","*.github.com","*.githubusercontent.com","*.github.io","*.gitlab.com","*.tesla.com","*.nvidia.com","*.amd.com","*.intel.com","*.oracle.com","*.samsung.com","*.sony.com","*.paypal.com","*.netflix.com","*.spotify.com","*.discord.com","*.telegram.org","*.whatsapp.com","*.facebook.com","*.instagram.com","*.twitter.com","*.x.com","*.tiktok.com","*.speedtest.net","*.wikimedia.org","*.steampowered.com","*.steamcommunity.com","*.steamstatic.com","*.epicgames.com","*.riotgames.com","*.blizzard.com","*.cloudflare.com","*.cloudflare.net","*.cloudflare-dns.com","*.workers.dev","*.pages.dev","*.fastly.net","*.fastlylb.net","*.akamai.net","*.akamaiedge.net","*.akamaized.net","*.akamaihd.net","*.edgesuite.net","*.edgekey.net","*.cloudfront.net","*.jsdelivr.net","*.baidu.com","*.qq.com","*.weixin.qq.com","*.taobao.com","*.tmall.com","*.aliyun.com","*.aliyuncs.com","*.jd.com","*.163.com","*.sina.com.cn","*.bilibili.com","*.douyin.com","*.zhihu.com","*.weibo.com","*.bytedance.com","*.tencent.com","*.myqcloud.com","*.huaweicloud.com","hiddify","3x-ui","x-ui","s-ui","marzban","v2ray","v2board","sspanel","hy2.","hysteria.","vless.","vmess.","reality.","trojan.","tuic.","singbox.","sing-box.","xray."],
  "regions": {
    "jp": [{"domain":"ftp.tsukuba.wide.ad.jp","category":"mirror"},{"domain":"ftp.yz.yamagata-u.ac.jp","category":"mirror"},{"domain":"www.jpix.ad.jp","category":"telco"},{"domain":"www.kyocera.co.jp","category":"enterprise"},{"domain":"www.osaka-u.ac.jp","category":"edu"},{"domain":"www.kyushu-u.ac.jp","category":"edu"},{"domain":"www.nhk.or.jp","category":"enterprise"},{"domain":"www.jp-bank.japanpost.jp","category":"enterprise"},{"domain":"www.softbank.jp","category":"telco"}],
    "sg": [{"domain":"www.smu.edu.sg","category":"edu"},{"domain":"www.nus.edu.sg","category":"edu"},{"domain":"www.singaporetech.edu.sg","category":"edu"},{"domain":"www.sutd.edu.sg","category":"edu"},{"domain":"www.wilmar-international.com","category":"enterprise"},{"domain":"mirror.freedif.org","category":"mirror"},{"domain":"mirror.jingk.ai","category":"mirror"},{"domain":"www.starhub.com","category":"telco"},{"domain":"www.imda.gov.sg","category":"enterprise"}],
    "hk": [{"domain":"www.hsu.edu.hk","category":"edu"},{"domain":"www.hko.gov.hk","category":"enterprise"},{"domain":"www.towngas.com","category":"enterprise"},{"domain":"www.astri.org","category":"edu"},{"domain":"www.hkbn.net","category":"telco"},{"domain":"www.mtr.com.hk","category":"enterprise"},{"domain":"www.cityu.edu.hk","category":"edu"},{"domain":"www.dahsing.com","category":"enterprise"},{"domain":"www.landsd.gov.hk","category":"enterprise"}],
    "uk": [{"domain":"www.birmingham.ac.uk","category":"edu"},{"domain":"www.bankofengland.co.uk","category":"enterprise"},{"domain":"www.arm.com","category":"enterprise"},{"domain":"www.leeds.ac.uk","category":"edu"},{"domain":"www.nhs.uk","category":"enterprise"},{"domain":"www.reading.ac.uk","category":"edu"},{"domain":"www.st-andrews.ac.uk","category":"edu"},{"domain":"www.aa.net.uk","category":"telco"},{"domain":"www.shell.co.uk","category":"enterprise"}],
    "us": [{"domain":"www.washington.edu","category":"edu"},{"domain":"mirror.arizona.edu","category":"mirror"},{"domain":"mirror.umd.edu","category":"mirror"},{"domain":"mirrors.kernel.org","category":"mirror"},{"domain":"www.honeywell.com","category":"enterprise"},{"domain":"www.ti.com","category":"enterprise"},{"domain":"mirrors.mit.edu","category":"mirror"},{"domain":"www.internet2.edu","category":"telco"},{"domain":"mirrors.ocf.berkeley.edu","category":"mirror"}],
    "my": [{"domain":"www.petronas.com","category":"enterprise"},{"domain":"www.apu.edu.my","category":"edu"},{"domain":"www.ipserverone.com","category":"enterprise"},{"domain":"www.ijm.com","category":"enterprise"},{"domain":"www.maxis.com.my","category":"telco"},{"domain":"www.unifi.com.my","category":"telco"},{"domain":"www.mmu.edu.my","category":"edu"},{"domain":"www.curtin.edu.my","category":"edu"},{"domain":"www.help.edu.my","category":"edu"}],
    "de": [{"domain":"www.continental.com","category":"enterprise"},{"domain":"www.uni-kiel.de","category":"edu"},{"domain":"www.uni-leipzig.de","category":"edu"},{"domain":"www.bundesbank.de","category":"enterprise"},{"domain":"www.fau.de","category":"edu"},{"domain":"www.hetzner.com","category":"telco"},{"domain":"www.denic.de","category":"telco"},{"domain":"www.uni-freiburg.de","category":"edu"},{"domain":"www.tu-dresden.de","category":"edu"}],
    "default": [{"domain":"www.sidn.nl","category":"telco"},{"domain":"mirror.init7.net","category":"mirror"},{"domain":"www.uva.nl","category":"edu"},{"domain":"www.tuwien.at","category":"edu"},{"domain":"www.dtu.dk","category":"edu"},{"domain":"www.uio.no","category":"edu"},{"domain":"www.canonical.com","category":"enterprise"},{"domain":"www.debian.org","category":"enterprise"},{"domain":"www.univie.ac.at","category":"edu"}]
  }
}
__EMBEDDED_SNI_POOL_JSON__
    # === EMBEDDED_POOL_END ===
}

# ==============================================================================
# Core Pure Functions (Exported for Unit Tests)
# ==============================================================================

# is_valid_domain <domain>
# Returns 0 if valid DNS hostname (non-IP, safe characters, RFC-style labels), 1 otherwise.
is_valid_domain() {
    local d="${1:-}"
    local nl
    [ "$#" -eq 1 ] || return 1
    [ -n "$d" ] || return 1

    # Reject newlines explicitly
    nl="$(printf '\nX')"
    nl="${nl%X}"
    case "$d" in
        *"$nl"*) return 1 ;;
    esac

    # Only ASCII letters, digits, hyphens, and dots
    case "$d" in
        *[!A-Za-z0-9.-]*) return 1 ;;
    esac

    # Length 4..253
    [ "${#d}" -ge 4 ] && [ "${#d}" -le 253 ] || return 1

    # Must contain at least one dot; no leading/trailing dot/hyphen; no adjacent dot/hyphen combinations
    case "$d" in
        *.*) ;;
        *) return 1 ;;
    esac
    case "$d" in
        .*|*.|-*|*-|*..*|*.-*|*-.*) return 1 ;;
    esac

    # Validate each label (1..63 chars) and TLD (>=2 chars, not all digits)
    local old_ifs="$IFS"
    local label=""
    local last_label=""
    local label_count=0
    IFS='.'
    # shellcheck disable=SC2086
    set -- $d
    IFS="$old_ifs"

    for label in "$@"; do
        [ -n "$label" ] || return 1
        [ "${#label}" -le 63 ] || return 1
        case "$label" in
            -*|*-) return 1 ;;
        esac
        last_label="$label"
        label_count=$((label_count + 1))
    done

    [ "$label_count" -ge 2 ] || return 1
    [ "${#last_label}" -ge 2 ] || return 1
    # Reject numeric-only TLD (e.g., IPv4 addresses like 1.2.3.4)
    case "$last_label" in
        *[A-Za-z]*) ;;
        *) return 1 ;;
    esac

    return 0
}

# _emit_default_blacklist_rules
# Extracts rules from LOADED_BLACKLIST_FILE or embedded JSON (works with or without jq).
_emit_default_blacklist_rules() {
    if [ -n "${LOADED_BLACKLIST_FILE:-}" ] && [ -f "$LOADED_BLACKLIST_FILE" ]; then
        cat "$LOADED_BLACKLIST_FILE"
        return 0
    fi
    if command -v jq >/dev/null 2>&1; then
        emit_embedded_pool_json | jq -r '.blacklist[]? // empty' 2>/dev/null
        return 0
    fi
    # Pure awk fallback if jq is unavailable during standalone sourcing
    # Supports both compact single-line ("blacklist": ["a","b"]) and multi-line JSON arrays.
    emit_embedded_pool_json | awk '
        /"blacklist"[[:space:]]*:/ {
            in_bl = 1
            sub(/^.*"blacklist"[[:space:]]*:[[:space:]]*\[/, "")
        }
        in_bl {
            line = $0
            end_found = 0
            if (index(line, "]") > 0) {
                sub(/\].*$/, "", line)
                end_found = 1
            }
            while (match(line, /"[^"]+"/)) {
                s = substr(line, RSTART + 1, RLENGTH - 2)
                if (s != "") print s
                line = substr(line, RSTART + RLENGTH)
            }
            if (end_found) {
                in_bl = 0
                exit
            }
        }
    '
}

# _awk_check_blacklist <lowercase_domain>
# Reads blacklist rules from stdin (1 per line, supports # comments, exact, *.suffix,
# glob *, prefix., and substring keywords). Exits 0 if matched, 1 if allowed.
_awk_check_blacklist() {
    awk -v dom="$1" '
        BEGIN { matched = 0 }
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/#.*/, "", line)
            gsub(/^[ \t]+|[ \t]+$/, "", line)
            if (line == "") next
            rule = tolower(line)

            if (substr(rule, 1, 2) == "*.") {
                suf = substr(rule, 3)
                if (suf != "" && (dom == suf || (length(dom) > length(suf) && substr(dom, length(dom) - length(suf)) == "." suf))) {
                    matched = 1; exit 0
                }
            } else if (index(rule, "*") > 0) {
                # Convert simple glob to anchored ERE safely (POSIX-portable across BusyBox/mawk/gawk)
                re = ""
                rlen = length(rule)
                for (ci = 1; ci <= rlen; ci++) {
                    ch = substr(rule, ci, 1)
                    if (ch == "*") {
                        re = re ".*"
                    } else if (index(".+?^$()[]{}|\\", ch) > 0) {
                        re = re "\\" ch
                    } else {
                        re = re ch
                    }
                }
                if (dom ~ ("^" re "$")) {
                    matched = 1; exit 0
                }
            } else if (substr(rule, length(rule), 1) == ".") {
                # Label prefix rule e.g. hy2., vless., reality.
                rlen = length(rule)
                if (substr(dom, 1, rlen) == rule || index(dom, "." rule) > 0) {
                    matched = 1; exit 0
                }
            } else if (index(rule, ".") > 0) {
                # Exact domain rule (also blocks subdomains)
                if (dom == rule || (length(dom) > length(rule) && substr(dom, length(dom) - length(rule)) == "." rule)) {
                    matched = 1; exit 0
                }
            } else {
                # Proxy/panel keyword substring rule e.g. hiddify, 3x-ui, x-ui
                if (index(dom, rule) > 0) {
                    matched = 1; exit 0
                }
            }
        }
        END { exit (matched ? 0 : 1) }
    '
}

# is_blacklisted <domain> [blacklist_file_or_rules]
# Returns 0 if domain is blacklisted, 1 if allowed.
is_blacklisted() {
    local raw_dom="${1:-}"
    local bl_src="${2:-}"
    [ -n "$raw_dom" ] || return 1

    local dom
    dom="$(printf '%s' "$raw_dom" | tr 'A-Z' 'a-z')"
    dom="${dom%.}"

    if [ -n "$bl_src" ] && [ -f "$bl_src" ]; then
        _awk_check_blacklist "$dom" < "$bl_src"
        return $?
    fi

    if [ -n "$bl_src" ]; then
        printf '%s\n' "$bl_src" | tr ' \t,' '\n' | _awk_check_blacklist "$dom"
        return $?
    fi

    _emit_default_blacklist_rules | _awk_check_blacklist "$dom"
    return $?
}

# _parse_ipv4_octets <ip> -> sets _IP_O1.._IP_O4, returns 0 if valid IPv4 else 1
_parse_ipv4_octets() {
    local ip="$1"
    local old_ifs="$IFS"
    local _oct=""
    case "$ip" in
        *[!0-9.]*|.*|*.|*..*) return 1 ;;
    esac
    IFS='.'
    # shellcheck disable=SC2086
    set -- $ip
    IFS="$old_ifs"
    [ "$#" -eq 4 ] || return 1
    for _oct in "$1" "$2" "$3" "$4"; do
        [ -n "$_oct" ] || return 1
        [ "${#_oct}" -le 3 ] || return 1
        case "$_oct" in
            0?*) return 1 ;;
        esac
        [ "$_oct" -ge 0 ] && [ "$_oct" -le 255 ] || return 1
    done
    _IP_O1="$1"
    _IP_O2="$2"
    _IP_O3="$3"
    _IP_O4="$4"
    return 0
}

# is_private_ip <ip>
# Returns 0 if IP is private/loopback/CGNAT/link-local/multicast/reserved, 1 if public.
is_private_ip() {
    local ip="${1:-}"
    [ -n "$ip" ] || return 1

    # Strip optional IPv6 brackets and whitespace
    ip="$(printf '%s' "$ip" | tr -d '[] \t\r\n' | tr 'A-Z' 'a-z')"
    [ -n "$ip" ] || return 1

    # IPv4 check
    if _parse_ipv4_octets "$ip"; then
        local a="$_IP_O1"
        local b="$_IP_O2"
        local c="$_IP_O3"
        # 0.0.0.0/8 (unspecified), 10.0.0.0/8 (RFC1918), 127.0.0.0/8 (loopback)
        [ "$a" -eq 0 ] || [ "$a" -eq 10 ] || [ "$a" -eq 127 ] && return 0
        # 100.64.0.0/10 (RFC6598 CGNAT: 100.64..127)
        [ "$a" -eq 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 0
        # 169.254.0.0/16 (link-local)
        [ "$a" -eq 169 ] && [ "$b" -eq 254 ] && return 0
        # 172.16.0.0/12 (RFC1918: 172.16..31)
        [ "$a" -eq 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 0
        # 192.0.0.0/24, 192.0.2.0/24 (IETF / TEST-NET-1)
        [ "$a" -eq 192 ] && [ "$b" -eq 0 ] && { [ "$c" -eq 0 ] || [ "$c" -eq 2 ]; } && return 0
        # 192.168.0.0/16 (RFC1918)
        [ "$a" -eq 192 ] && [ "$b" -eq 168 ] && return 0
        # 198.18.0.0/15 (benchmarking: 198.18..19)
        [ "$a" -eq 198 ] && [ "$b" -ge 18 ] && [ "$b" -le 19 ] && return 0
        # 198.51.100.0/24 (TEST-NET-2)
        [ "$a" -eq 198 ] && [ "$b" -eq 51 ] && [ "$c" -eq 100 ] && return 0
        # 203.0.113.0/24 (TEST-NET-3)
        [ "$a" -eq 203 ] && [ "$b" -eq 0 ] && [ "$c" -eq 113 ] && return 0
        # 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved/broadcast)
        [ "$a" -ge 224 ] && return 0
        return 1
    fi

    # IPv6 check
    case "$ip" in
        *:*)
            # Strip zone index (%eth0) if present
            ip="${ip%%\%*}"
            case "$ip" in
                ::|::0|::1|0:0:0:0:0:0:0:0|0:0:0:0:0:0:0:1) return 0 ;;
                ::ffff:*)
                    local mapped="${ip#::ffff:}"
                    if _parse_ipv4_octets "$mapped"; then
                        is_private_ip "$mapped"
                        return $?
                    fi
                    return 0
                    ;;
                fc*|fd*) return 0 ;;
                fe8*|fe9*|fea*|feb*) return 0 ;;
                ff*) return 0 ;;
                2001:db8:*|2001:0db8:*) return 0 ;;
            esac
            return 1
            ;;
    esac

    return 1
}

# is_cloudflare_ip <ip>
# Returns 0 if IP falls inside official Cloudflare IPv4/IPv6 CIDR ranges, 1 otherwise.
is_cloudflare_ip() {
    local ip="${1:-}"
    [ -n "$ip" ] || return 1

    ip="$(printf '%s' "$ip" | tr -d '[] \t\r\n' | tr 'A-Z' 'a-z')"
    [ -n "$ip" ] || return 1

    # Official Cloudflare IPv4 CIDRs (https://www.cloudflare.com/ips-v4)
    if _parse_ipv4_octets "$ip"; then
        local a="$_IP_O1"
        local b="$_IP_O2"
        local c="$_IP_O3"
        # 173.245.48.0/20
        [ "$a" -eq 173 ] && [ "$b" -eq 245 ] && [ "$c" -ge 48 ] && [ "$c" -le 63 ] && return 0
        # 103.21.244.0/22
        [ "$a" -eq 103 ] && [ "$b" -eq 21 ] && [ "$c" -ge 244 ] && [ "$c" -le 247 ] && return 0
        # 103.22.200.0/22
        [ "$a" -eq 103 ] && [ "$b" -eq 22 ] && [ "$c" -ge 200 ] && [ "$c" -le 203 ] && return 0
        # 103.31.4.0/22
        [ "$a" -eq 103 ] && [ "$b" -eq 31 ] && [ "$c" -ge 4 ] && [ "$c" -le 7 ] && return 0
        # 141.101.64.0/18
        [ "$a" -eq 141 ] && [ "$b" -eq 101 ] && [ "$c" -ge 64 ] && [ "$c" -le 127 ] && return 0
        # 108.162.192.0/18
        [ "$a" -eq 108 ] && [ "$b" -eq 162 ] && [ "$c" -ge 192 ] && [ "$c" -le 255 ] && return 0
        # 190.93.240.0/20
        [ "$a" -eq 190 ] && [ "$b" -eq 93 ] && [ "$c" -ge 240 ] && [ "$c" -le 255 ] && return 0
        # 188.114.96.0/20
        [ "$a" -eq 188 ] && [ "$b" -eq 114 ] && [ "$c" -ge 96 ] && [ "$c" -le 111 ] && return 0
        # 197.234.240.0/22
        [ "$a" -eq 197 ] && [ "$b" -eq 234 ] && [ "$c" -ge 240 ] && [ "$c" -le 243 ] && return 0
        # 198.41.128.0/17
        [ "$a" -eq 198 ] && [ "$b" -eq 41 ] && [ "$c" -ge 128 ] && [ "$c" -le 255 ] && return 0
        # 162.158.0.0/15
        [ "$a" -eq 162 ] && [ "$b" -ge 158 ] && [ "$b" -le 159 ] && return 0
        # 104.16.0.0/13 (104.16..23) and 104.24.0.0/14 (104.24..27)
        [ "$a" -eq 104 ] && [ "$b" -ge 16 ] && [ "$b" -le 27 ] && return 0
        # 172.64.0.0/13 (172.64..71)
        [ "$a" -eq 172 ] && [ "$b" -ge 64 ] && [ "$b" -le 71 ] && return 0
        # 131.0.72.0/22
        [ "$a" -eq 131 ] && [ "$b" -eq 0 ] && [ "$c" -ge 72 ] && [ "$c" -le 75 ] && return 0
        return 1
    fi

    # Official Cloudflare IPv6 CIDRs (https://www.cloudflare.com/ips-v6)
    case "$ip" in
        2400:cb00:*|2606:4700:*|2803:f800:*|2405:b500:*|2405:8100:*|2c0f:f248:*)
            return 0
            ;;
        2a06:98c[0-7]:*)
            return 0
            ;;
    esac

    return 1
}

# detect_cdn_from_headers [headers_string_or_file]
# Reads stdin if no argument is given. Prints: cloudflare|cloudfront|fastly|akamai|edgeone|none
detect_cdn_from_headers() {
    local raw=""
    local nl
    nl="$(printf '\nX')"
    nl="${nl%X}"

    if [ "$#" -ge 1 ]; then
        case "$1" in
            *"$nl"*)
                raw="$1"
                ;;
            *)
                if [ -f "$1" ] && [ -r "$1" ]; then
                    raw="$(cat "$1")"
                else
                    raw="$1"
                fi
                ;;
        esac
    else
        raw="$(cat)"
    fi

    printf '%s\n' "$raw" | tr -d '\r' | tr 'A-Z' 'a-z' | awk '
        BEGIN { cdn = "none" }
        /^cf-ray:/ || /^cf-cache-status:/ || /^cf-mitigated:/ || /^server:[[:space:]]*cloudflare/ {
            cdn = "cloudflare"; exit
        }
        /^x-amz-cf-id:/ || /^x-amz-cf-pop:/ || /^server:[[:space:]]*cloudfront/ || (/^via:/ && /cloudfront/) {
            if (cdn == "none") cdn = "cloudfront"
        }
        /^x-fastly-request-id:/ || /^fastly-debug-digest:/ || /^x-served-by:/ {
            if (cdn == "none") cdn = "fastly"
        }
        /^x-akamai-/ || /^akamai-grn:/ || /^akamai-origin-hop:/ || /^server:[[:space:]]*akamai/ || (/akamai/ && (/^server:/ || /^x-/ || /^via:/)) {
            if (cdn == "none") cdn = "akamai"
        }
        /^eo-log-uuid:/ || /^eo-cache-status:/ || /^x-nws-log-uuid:/ || /^server:[[:space:]]*edgeone/ {
            if (cdn == "none") cdn = "edgeone"
        }
        END { print cdn }
    '
}

# cert_days_remaining <not_after_str> [now_epoch]
# Pure POSIX awk Gregorian-to-epoch calculation (no date -d, no gawk extensions).
# Accepts e.g. "May  5 12:00:00 2027 GMT" or "notAfter=May  5 12:00:00 2027 GMT".
cert_days_remaining() {
    local not_after="${1:-}"
    local now_epoch="${2:-}"

    [ -n "$not_after" ] || return 1
    if [ -z "$now_epoch" ]; then
        now_epoch="$(date -u +%s)"
    fi

    awk -v s="$not_after" -v now="$now_epoch" '
        BEGIN {
            sub(/^[[:space:]]*notAfter[[:space:]]*=[[:space:]]*/, "", s)
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            n = split(s, f, /[ \t]+/)
            if (n < 4) exit 1

            mon_str = tolower(f[1])
            day = f[2] + 0
            hms = f[3]
            year = f[4] + 0

            m_map["jan"] = 1; m_map["feb"] = 2; m_map["mar"] = 3
            m_map["apr"] = 4; m_map["may"] = 5; m_map["jun"] = 6
            m_map["jul"] = 7; m_map["aug"] = 8; m_map["sep"] = 9
            m_map["oct"] = 10; m_map["nov"] = 11; m_map["dec"] = 12

            if (!(mon_str in m_map)) exit 1
            mon = m_map[mon_str]

            tn = split(hms, t, /:/)
            if (tn != 3) exit 1
            hh = t[1] + 0
            mm = t[2] + 0
            ss = t[3] + 0

            if (year < 1970 || day < 1 || day > 31) exit 1

            # Howard Hinnant civil-to-days algorithm (exact Gregorian including leap years)
            y = year
            m = mon
            if (m <= 2) {
                y = y - 1
                m = m + 9
            } else {
                m = m - 3
            }
            era = int(y / 400)
            yoe = y - era * 400
            doy = int((153 * m + 2) / 5) + day - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            days_since_epoch = era * 146097 + doe - 719468

            cert_epoch = days_since_epoch * 86400 + hh * 3600 + mm * 60 + ss
            diff = cert_epoch - (now + 0)
            if (diff >= 0) {
                rem = int(diff / 86400)
            } else {
                rem = int((diff - 86399) / 86400)
            }
            printf "%d\n", rem
        }
    '
}

# _iso8601_to_epoch <YYYY-MM-DDTHH:MM:SSZ>
# Pure POSIX awk converter for pool generated_at TTL validation (no date -d).
_iso8601_to_epoch() {
    local iso="${1:-}"
    [ -n "$iso" ] || return 1
    awk -v s="$iso" '
        BEGIN {
            sub(/Z$/, "", s)
            sub(/\.[0-9]+$/, "", s)
            n = split(s, parts, /[T ]/)
            if (n < 1) exit 1
            dn = split(parts[1], d, /-/)
            if (dn != 3) exit 1
            year = d[1] + 0; mon = d[2] + 0; day = d[3] + 0
            hh = 0; mm = 0; ss = 0
            if (n >= 2) {
                tn = split(parts[2], t, /:/)
                if (tn >= 2) {
                    hh = t[1] + 0; mm = t[2] + 0
                    if (tn >= 3) ss = t[3] + 0
                }
            }
            if (year < 1970 || mon < 1 || mon > 12 || day < 1 || day > 31) exit 1
            y = year; m = mon
            if (m <= 2) { y = y - 1; m = m + 9 } else { m = m - 3 }
            era = int(y / 400)
            yoe = y - era * 400
            doy = int((153 * m + 2) / 5) + day - 1
            doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
            days = era * 146097 + doe - 719468
            printf "%.0f\n", days * 86400 + hh * 3600 + mm * 60 + ss
        }
    '
}

# compute_score <rtt_ms> <cdn_type> <kex> <http_code> <cert_days>
# Weighted 0..100 score:
#   RTT (55) + Non-CDN directness (25/10/0) + MLKEM768 (5) + HTTP (10/5/0) + Cert days (5/2/0)
compute_score() {
    local rtt_ms="${1:-9999}"
    local cdn_type="${2:-none}"
    local kex="${3:-X25519}"
    local http_code="${4:-0}"
    local cert_days="${5:-0}"

    awk -v rtt="$rtt_ms" -v cdn="$cdn_type" -v kex="$kex" -v code="$http_code" -v days="$cert_days" '
        BEGIN {
            r = rtt + 0
            if (r < 0) r = 0

            # 1. RTT score (0..55)
            if (r <= 10) {
                s_rtt = 55
            } else if (r <= 50) {
                s_rtt = 55 - (r - 10) * 7.0 / 40.0
            } else if (r <= 150) {
                s_rtt = 48 - (r - 50) * 18.0 / 100.0
            } else if (r <= 300) {
                s_rtt = 30 - (r - 150) * 18.0 / 150.0
            } else if (r <= 600) {
                s_rtt = 12 - (r - 300) * 10.0 / 300.0
            } else if (r <= 1000) {
                s_rtt = 2 - (r - 600) * 2.0 / 400.0
            } else {
                s_rtt = 0
            }

            # 2. CDN / Direct origin score (0..25)
            c = tolower(cdn)
            if (c == "none" || c == "direct" || c == "origin" || c == "") {
                s_cdn = 25
            } else if (c == "cloudflare" || c == "cf") {
                s_cdn = 0
            } else {
                # Akamai / CloudFront / Fastly / EdgeOne / other CDN
                s_cdn = 10
            }

            # 3. Post-quantum KEX bonus (0..5)
            k = tolower(kex)
            if (index(k, "mlkem768") > 0 || k == "1" || k == "true") {
                s_kex = 5
            } else {
                s_kex = 0
            }

            # 4. HTTP status code score (0..10)
            hc = code + 0
            if (hc == 200 || hc == 204 || hc == 301 || hc == 302) {
                s_http = 10
            } else if (hc == 403 || hc == 404) {
                s_http = 5
            } else if (hc >= 200 && hc < 400) {
                s_http = 8
            } else {
                s_http = 0
            }

            # 5. Certificate remaining validity bonus (0..5)
            d = days + 0
            if (d >= 60) {
                s_cert = 5
            } else if (d >= 30) {
                s_cert = 2
            } else {
                s_cert = 0
            }

            total = int(s_rtt + s_cdn + s_kex + s_http + s_cert + 0.5)
            if (total < 0) total = 0
            if (total > 100) total = 100
            printf "%d\n", total
        }
    '
}

# resolve_region_fallback_order <region>
# Prints space-separated ordered fallback list of pool region keys ending in "default".
resolve_region_fallback_order() {
    local r
    r="$(printf '%s' "${1:-}" | tr -d ' \t\r\n' | tr 'A-Z' 'a-z')"

    case "$r" in
        jp)
            printf '%s\n' "jp sg hk default"
            ;;
        sg)
            printf '%s\n' "sg my jp hk default"
            ;;
        hk)
            printf '%s\n' "hk jp sg default"
            ;;
        my)
            printf '%s\n' "my sg hk jp default"
            ;;
        uk|gb)
            printf '%s\n' "uk de us default"
            ;;
        de)
            printf '%s\n' "de uk us default"
            ;;
        us)
            printf '%s\n' "us uk jp default"
            ;;
        tw|mo)
            printf '%s\n' "hk jp sg default"
            ;;
        kr)
            printf '%s\n' "jp hk sg default"
            ;;
        th|vn|id|ph|au|nz|in)
            printf '%s\n' "sg my jp default"
            ;;
        fr|nl|ch|at|be|lu|pl|cz|dk|se|no|fi|es|it|ie|pt)
            printf '%s\n' "de uk default"
            ;;
        ca|mx|br)
            printf '%s\n' "us default"
            ;;
        ru|kz|ua|tr)
            printf '%s\n' "de sg default"
            ;;
        default|"")
            printf '%s\n' "default"
            ;;
        *)
            printf '%s\n' "default"
            ;;
    esac
}

# patch_yyds_script <in_file> <out_file> <sni>
# Validates upstream anchors (REALITY_SNI + addons.mozilla.org), replaces all occurrences
# of addons.mozilla.org with <sni>, and verifies bash -n syntax.
patch_yyds_script() {
    local in_file="${1:-}"
    local out_file="${2:-}"
    local sni="${3:-}"

    if [ -z "$in_file" ] || [ ! -f "$in_file" ] || [ -z "$out_file" ]; then
        log_err "patch_yyds_script: invalid arguments (in_file='$in_file', out_file='$out_file')"
        return 1
    fi
    if ! is_valid_domain "$sni"; then
        log_err "patch_yyds_script: invalid SNI domain '$sni'"
        return 1
    fi

    # Upstream anchor verification
    if ! grep -q 'REALITY_SNI' "$in_file"; then
        log_err "patch_yyds_script: upstream anchor 'REALITY_SNI' missing in $in_file"
        return 1
    fi
    if ! grep -q 'addons\.mozilla\.org' "$in_file"; then
        log_err "patch_yyds_script: upstream anchor 'addons.mozilla.org' missing in $in_file"
        return 1
    fi

    awk -v target="$sni" '{ gsub(/addons\.mozilla\.org/, target); print }' "$in_file" > "$out_file" || return 1

    if [ ! -s "$out_file" ]; then
        log_err "patch_yyds_script: generated empty output file"
        return 1
    fi
    if grep -q 'addons\.mozilla\.org' "$out_file"; then
        log_err "patch_yyds_script: residual 'addons.mozilla.org' still present in output"
        return 1
    fi
    if ! grep -Fq "$sni" "$out_file"; then
        log_err "patch_yyds_script: replacement SNI '$sni' not found in output"
        return 1
    fi
    if command -v bash >/dev/null 2>&1; then
        if ! bash -n "$out_file" 2>/dev/null; then
            log_err "patch_yyds_script: bash -n syntax check failed on $out_file"
            return 1
        fi
    fi

    return 0
}

# patch_fscarmen_script <in_file> <out_file> <sni>
# Validates TLS_SERVER_DEFAULT anchor, replaces default SNI, and verifies bash -n syntax.
patch_fscarmen_script() {
    local in_file="${1:-}"
    local out_file="${2:-}"
    local sni="${3:-}"

    if [ -z "$in_file" ] || [ ! -f "$in_file" ] || [ -z "$out_file" ]; then
        log_err "patch_fscarmen_script: invalid arguments (in_file='$in_file', out_file='$out_file')"
        return 1
    fi
    if ! is_valid_domain "$sni"; then
        log_err "patch_fscarmen_script: invalid SNI domain '$sni'"
        return 1
    fi

    if ! grep -q 'TLS_SERVER_DEFAULT' "$in_file"; then
        log_err "patch_fscarmen_script: upstream anchor 'TLS_SERVER_DEFAULT' missing in $in_file"
        return 1
    fi

    awk -v target="$sni" '
        /^[[:space:]]*TLS_SERVER_DEFAULT=/ {
            if ($0 ~ /addons\.mozilla\.org/) {
                gsub(/addons\.mozilla\.org/, target)
            } else {
                sub(/TLS_SERVER_DEFAULT=[^[:space:]#;]+/, "TLS_SERVER_DEFAULT=" target)
            }
            replaced++
        }
        { print }
        END {
            if (replaced < 1) exit 2
        }
    ' "$in_file" > "$out_file" || {
        log_err "patch_fscarmen_script: failed to patch TLS_SERVER_DEFAULT in $in_file"
        return 1
    }

    if [ ! -s "$out_file" ]; then
        log_err "patch_fscarmen_script: generated empty output file"
        return 1
    fi
    if command -v bash >/dev/null 2>&1; then
        if ! bash -n "$out_file" 2>/dev/null; then
            log_err "patch_fscarmen_script: bash -n syntax check failed on $out_file"
            return 1
        fi
    fi

    return 0
}

# fix_yyds_anytls_cache [config_path] [cache_path] [protocols_path]
# Workaround for upstream yyds bug: when AnyTLS Reality (5) is installed without VLESS Reality (4),
# create_config() omits REALITY_SNI from .config_cache. Extracts server_name from config.json and
# writes REALITY_SNI=<sni> idempotently to .config_cache.
fix_yyds_anytls_cache() {
    local cfg="${1:-${SINGBOX_CONFIG:-/etc/sing-box/config.json}}"
    local cache="${2:-${SINGBOX_CACHE:-/etc/sing-box/.config_cache}}"
    local proto="${3:-${SINGBOX_PROTOCOLS:-/etc/sing-box/.protocols}}"

    [ -f "$cfg" ] || return 0

    local has_anytls=0
    if [ -f "$proto" ] && grep -Eq '^ENABLE_ANYTLS=true([[:space:]]|$)' "$proto"; then
        has_anytls=1
    elif [ -f "$cache" ] && grep -Eq '^ENABLE_ANYTLS=true([[:space:]]|$)' "$cache"; then
        has_anytls=1
    elif command -v jq >/dev/null 2>&1; then
        if [ "$(jq -r '[.inbounds[]? | select(.type=="anytls" and .tls.reality.enabled==true)] | length' "$cfg" 2>/dev/null || echo 0)" -gt 0 ]; then
            has_anytls=1
        fi
    elif grep -q '"type"[[:space:]]*:[[:space:]]*"anytls"' "$cfg"; then
        has_anytls=1
    fi

    [ "$has_anytls" -eq 1 ] || return 0

    # Idempotency: if cache already contains a non-empty REALITY_SNI=, leave untouched
    if [ -f "$cache" ] && grep -Eq '^REALITY_SNI=[^[:space:]]+' "$cache"; then
        return 0
    fi

    local sni=""
    if command -v jq >/dev/null 2>&1; then
        sni="$(jq -r '
            (.inbounds[]? | select(.type=="anytls" and .tls.reality.enabled==true) | (.tls.server_name // .tls.reality.handshake.server // empty)),
            (.inbounds[]? | select(.tls.reality.enabled==true) | (.tls.server_name // .tls.reality.handshake.server // empty))
        ' "$cfg" 2>/dev/null | head -n 1 | tr -d ' \t\r\n')"
    fi

    # Pure awk fallback if jq is unavailable
    if [ -z "$sni" ]; then
        sni="$(awk '
            /"type"[[:space:]]*:[[:space:]]*"anytls"/ { in_any = 1 }
            in_any && /"server_name"[[:space:]]*:/ {
                s = $0
                sub(/^.*"server_name"[[:space:]]*:[[:space:]]*"/, "", s)
                sub(/".*$/, "", s)
                if (s != "") { print s; exit }
            }
        ' "$cfg" | tr -d ' \t\r\n')"
    fi

    if [ -z "$sni" ] || ! is_valid_domain "$sni"; then
        return 0
    fi

    local cache_dir
    cache_dir="$(dirname "$cache")"
    [ -d "$cache_dir" ] || mkdir -p "$cache_dir"

    if [ -f "$cache" ] && grep -q '^REALITY_SNI=' "$cache"; then
        local tmp_cache="${cache}.tmp.$$"
        awk -v val="$sni" '
            /^REALITY_SNI=/ { print "REALITY_SNI=" val; next }
            { print }
        ' "$cache" > "$tmp_cache" && mv -f "$tmp_cache" "$cache"
    else
        printf 'REALITY_SNI=%s\n' "$sni" >> "$cache"
    fi

    log_info "Fixed upstream AnyTLS cache bug: backfilled REALITY_SNI=${sni} into ${cache}"
    return 0
}

# ==============================================================================
# Environment, Dependency & Network Capability Probing
# ==============================================================================
cleanup() {
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    if [ -n "${_SB_SELF_CLEANUP_FILE:-}" ] && [ -f "$_SB_SELF_CLEANUP_FILE" ]; then
        rm -f "$_SB_SELF_CLEANUP_FILE"
    fi
}

apply_gh_proxy() {
    local url="$1"
    if [ -n "${GH_PROXY:-}" ]; then
        case "$url" in
            https://raw.githubusercontent.com/*|https://github.com/*)
                printf '%s/%s\n' "${GH_PROXY%/}" "$url"
                return 0
                ;;
        esac
    fi
    printf '%s\n' "$url"
}

ensure_dependencies() {
    local missing=""
    local bin
    for bin in curl openssl jq awk; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            missing="${missing} ${bin}"
        fi
    done

    local has_ca=0
    local ca_path=""
    for ca_path in \
        /etc/ssl/certs/ca-certificates.crt \
        /etc/pki/tls/certs/ca-bundle.crt \
        /etc/ssl/ca-bundle.pem \
        /etc/ssl/cert.pem; do
        if [ -r "$ca_path" ]; then
            has_ca=1
            break
        fi
    done
    if [ "$has_ca" -eq 0 ]; then
        missing="${missing} ca-certificates"
    fi

    missing="$(printf '%s' "$missing" | sed 's/^[[:space:]]*//')"
    [ -z "$missing" ] && return 0

    if [ "$(id -u)" -ne 0 ]; then
        log_err "Missing required dependencies: ${missing}"
        log_err "Not running as root. Please install them manually, e.g.:"
        log_err "  Alpine: apk add --no-cache bash curl openssl jq ca-certificates"
        log_err "  Debian/Ubuntu: sudo apt-get update && sudo apt-get install -y bash curl openssl jq ca-certificates"
        log_err "  RHEL/CentOS: sudo dnf install -y bash curl openssl jq ca-certificates"
        return 1
    fi

    log_info "Installing missing dependencies: ${missing}..."
    if command -v apk >/dev/null 2>&1; then
        apk add --no-cache curl openssl jq ca-certificates >/dev/null
    elif command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl openssl jq ca-certificates gawk >/dev/null 2>&1 \
            || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl openssl jq ca-certificates mawk >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q curl openssl jq ca-certificates gawk >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q curl openssl jq ca-certificates gawk >/dev/null
    else
        log_err "Unsupported package manager. Install manually: ${missing}"
        return 1
    fi

    for bin in curl openssl jq awk; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            log_err "Dependency still missing after install attempt: ${bin}"
            return 1
        fi
    done
    return 0
}

detect_timeout_cmd() {
    if command -v timeout >/dev/null 2>&1; then
        if timeout 1 true >/dev/null 2>&1; then
            TIMEOUT_STYLE="standard"
            return 0
        elif timeout -t 1 true >/dev/null 2>&1; then
            TIMEOUT_STYLE="busybox-t"
            return 0
        fi
    fi
    TIMEOUT_STYLE="none"
    return 0
}

run_with_timeout() {
    local sec="$1"
    shift
    case "$TIMEOUT_STYLE" in
        standard)
            timeout "$sec" "$@"
            ;;
        busybox-t)
            timeout -t "$sec" "$@"
            ;;
        *)
            "$@"
            ;;
    esac
}

detect_openssl_caps() {
    local help_txt
    help_txt="$(openssl s_client -help 2>&1 || true)"

    case "$help_txt" in
        *-groups*) OPENSSL_HAS_GROUPS=1 ;;
        *) OPENSSL_HAS_GROUPS=0 ;;
    esac
    case "$help_txt" in
        *-verify_hostname*) OPENSSL_HAS_VERIFY_HOST=1 ;;
        *) OPENSSL_HAS_VERIFY_HOST=0 ;;
    esac
    case "$help_txt" in
        *-verify_return_error*) OPENSSL_HAS_VERIFY_ERR=1 ;;
        *) OPENSSL_HAS_VERIFY_ERR=0 ;;
    esac

    if [ "$OPENSSL_HAS_GROUPS" -eq 1 ] && openssl list -kem-algorithms 2>/dev/null | grep -qi 'X25519MLKEM768'; then
        OPENSSL_HAS_MLKEM=1
    else
        OPENSSL_HAS_MLKEM=0
    fi
}

detect_curl_caps() {
    local cver chelp
    cver="$(curl --version 2>/dev/null || true)"
    chelp="$(curl --help all 2>/dev/null || curl --help 2>/dev/null || true)"
    case "$cver" in
        *HTTP2*|*http2*|*nghttp2*) CURL_HAS_HTTP2=1 ;;
        *) CURL_HAS_HTTP2=0 ;;
    esac
    case "$chelp" in
        *--tlsv1.3*) CURL_HAS_TLS13=1 ;;
        *) CURL_HAS_TLS13=0 ;;
    esac
    case "$chelp" in
        *--curves*) CURL_HAS_CURVES=1 ;;
        *) CURL_HAS_CURVES=0 ;;
    esac
}

detect_ip_stack() {
    HAS_IPV4=0
    HAS_IPV6=0

    # Quick direct outbound probe (--noproxy '*' avoids local proxy distorting stack detection)
    if curl --noproxy '*' -4 -fsSL --max-time 3 --connect-timeout 2 https://1.1.1.1/cdn-cgi/trace >/dev/null 2>&1 \
       || curl --noproxy '*' -4 -fsSL --max-time 3 --connect-timeout 2 https://ifconfig.co/ip >/dev/null 2>&1 \
       || curl --noproxy '*' -4 -fsSL --max-time 3 --connect-timeout 2 https://api.ipify.org >/dev/null 2>&1; then
        HAS_IPV4=1
    fi

    if curl --noproxy '*' -6 -fsSL --max-time 3 --connect-timeout 2 https://[2606:4700:4700::1111]/cdn-cgi/trace >/dev/null 2>&1 \
       || curl --noproxy '*' -6 -fsSL --max-time 3 --connect-timeout 2 https://ifconfig.co/ip >/dev/null 2>&1; then
        HAS_IPV6=1
    fi

    if [ "$HAS_IPV4" -eq 1 ]; then
        IP_FAMILY_FLAG="-4"
    elif [ "$HAS_IPV6" -eq 1 ]; then
        IP_FAMILY_FLAG="-6"
    else
        # Offline or firewalled test host fallback: default -4 without failing detection
        HAS_IPV4=1
        IP_FAMILY_FLAG="-4"
    fi
}

# ==============================================================================
# Region Detection & Candidate Loading
# ==============================================================================
detect_region() {
    local r=""
    if [ -n "${REGION:-}" ]; then
        r="$(printf '%s' "$REGION" | tr -d ' \t\r\n' | tr 'A-Z' 'a-z')"
        printf '%s\n' "$r"
        return 0
    fi

    local raw=""
    local url=""
    # Multi-source GeoIP with short timeout (direct, ignoring local proxy env)
    for url in \
        "https://ipinfo.io/country" \
        "https://ifconfig.co/country-iso" \
        "https://ipapi.co/country"; do
        raw="$(curl --noproxy '*' "$IP_FAMILY_FLAG" -fsSL --max-time 3 --connect-timeout 2 "$url" 2>/dev/null | tr -d ' \t\r\n' | tr 'A-Z' 'a-z' || true)"
        case "$raw" in
            [a-z][a-z])
                if [ "$raw" != "xx" ] && [ "$raw" != "zz" ]; then
                    printf '%s\n' "$raw"
                    return 0
                fi
                ;;
        esac
    done

    # JSON source: api.country.is
    raw="$(curl --noproxy '*' "$IP_FAMILY_FLAG" -fsSL --max-time 3 --connect-timeout 2 "https://api.country.is" 2>/dev/null | jq -r '.country // empty' 2>/dev/null | tr -d ' \t\r\n' | tr 'A-Z' 'a-z' || true)"
    case "$raw" in
        [a-z][a-z])
            if [ "$raw" != "xx" ] && [ "$raw" != "zz" ]; then
                printf '%s\n' "$raw"
                return 0
            fi
            ;;
    esac

    printf '%s\n' "default"
    return 0
}

_check_pool_ttl() {
    local pool_json_file="$1"
    local gen_at ttl_hours gen_epoch now_epoch age_hours

    gen_at="$(jq -r '.generated_at // empty' "$pool_json_file" 2>/dev/null || true)"
    ttl_hours="$(jq -r '.ttl_hours // empty' "$pool_json_file" 2>/dev/null || true)"

    [ -n "$gen_at" ] && [ -n "$ttl_hours" ] || return 0
    case "$ttl_hours" in
        *[!0-9]*|"") return 0 ;;
    esac

    gen_epoch="$(_iso8601_to_epoch "$gen_at" 2>/dev/null || true)"
    [ -n "$gen_epoch" ] || return 0
    now_epoch="$(date -u +%s)"

    if [ "$now_epoch" -gt "$gen_epoch" ]; then
        age_hours=$(( (now_epoch - gen_epoch) / 3600 ))
        if [ "$age_hours" -gt "$ttl_hours" ]; then
            log_warn "SNI pool is stale (age=${age_hours}h > ttl_hours=${ttl_hours}h, generated_at=${gen_at}); continuing anyway."
        fi
    fi
}

load_pool_json() {
    local out_json="$1"
    local fetched=0

    if [ "${SNI_FALLBACK_ONLY:-0}" = "1" ]; then
        log_info "SNI_FALLBACK_ONLY=1: using embedded fallback SNI pool."
        emit_embedded_pool_json > "$out_json"
        return 0
    fi

    if [ -n "${SNI_POOL_URL:-}" ]; then
        local src_url="$SNI_POOL_URL"
        log_info "Loading SNI pool from SNI_POOL_URL: ${src_url}"
        case "$src_url" in
            file://*)
                local local_p="${src_url#file://}"
                if [ -r "$local_p" ] && cp "$local_p" "$out_json" 2>/dev/null; then
                    fetched=1
                fi
                ;;
            http://*|https://*)
                local req_url
                req_url="$(apply_gh_proxy "$src_url")"
                if curl "$IP_FAMILY_FLAG" -fsSL --retry 2 --retry-delay 1 --max-time 10 "$req_url" -o "$out_json" 2>/dev/null; then
                    fetched=1
                fi
                ;;
            *)
                if [ -r "$src_url" ] && cp "$src_url" "$out_json" 2>/dev/null; then
                    fetched=1
                fi
                ;;
        esac

        if [ "$fetched" -eq 1 ] && jq empty "$out_json" >/dev/null 2>&1; then
            _check_pool_ttl "$out_json"
            return 0
        fi
        log_warn "Failed to fetch or validate SNI_POOL_URL; falling back to embedded SNI pool."
    elif [ -n "${SCRIPT_DIR:-}" ] && [ -r "${SCRIPT_DIR}/pools/sni-pools.json" ]; then
        if jq empty "${SCRIPT_DIR}/pools/sni-pools.json" >/dev/null 2>&1; then
            log_info "Loading local SNI pool: ${SCRIPT_DIR}/pools/sni-pools.json"
            cp "${SCRIPT_DIR}/pools/sni-pools.json" "$out_json"
            _check_pool_ttl "$out_json"
            return 0
        fi
    fi

    log_info "Using embedded fallback SNI pool."
    emit_embedded_pool_json > "$out_json"
    return 0
}

prepare_blacklist_file() {
    local pool_json="$1"
    local bl_out="$2"

    : > "$bl_out"
    # Merge rules from loaded pool JSON + embedded pool + optional local pools/blacklist.txt
    jq -r '.blacklist[]? // empty' "$pool_json" 2>/dev/null >> "$bl_out" || true
    emit_embedded_pool_json | jq -r '.blacklist[]? // empty' 2>/dev/null >> "$bl_out" || true
    if [ -n "${SCRIPT_DIR:-}" ] && [ -r "${SCRIPT_DIR}/pools/blacklist.txt" ]; then
        cat "${SCRIPT_DIR}/pools/blacklist.txt" >> "$bl_out"
    fi
    LOADED_BLACKLIST_FILE="$bl_out"
}

extract_candidates() {
    local pool_json="$1"
    local region="$2"
    local out_file="$3"
    local raw_file="$WORK_DIR/candidates.raw"

    : > "$raw_file"
    : > "$out_file"

    local fallback_order
    fallback_order="$(resolve_region_fallback_order "$region")"
    # Prepend exact region key if not already first in fallback order
    local ordered_regions="$fallback_order"
    case " $fallback_order " in
        *" $region "*) ;;
        *)
            if [ -n "$region" ] && [ "$region" != "default" ]; then
                ordered_regions="$region $fallback_order"
            fi
            ;;
    esac

    local r
    for r in $ordered_regions; do
        jq -r --arg reg "$r" '
            (.regions[$reg] // [])[] |
            if type == "object" then (.domain // empty)
            elif type == "string" then .
            else empty
            end
        ' "$pool_json" 2>/dev/null >> "$raw_file" || true
    done

    # Also append optional subnet scan candidates if SCAN_SUBNET=1
    if [ "${SCAN_SUBNET:-0}" = "1" ]; then
        scan_subnet_candidates >> "$raw_file" || true
    fi

    # Deduplicate while preserving priority order, filter valid & non-blacklisted, cap CANDIDATE_LIMIT
    local seen_file="$WORK_DIR/candidates.seen"
    : > "$seen_file"
    local count=0
    local dom=""
    while IFS= read -r dom || [ -n "$dom" ]; do
        dom="$(printf '%s' "$dom" | tr -d ' \t\r' | tr 'A-Z' 'a-z')"
        dom="${dom%.}"
        [ -z "$dom" ] && continue
        is_valid_domain "$dom" || continue
        if is_blacklisted "$dom" "$LOADED_BLACKLIST_FILE"; then
            continue
        fi
        if grep -Fxq "$dom" "$seen_file" 2>/dev/null; then
            continue
        fi
        printf '%s\n' "$dom" >> "$seen_file"
        printf '%s\n' "$dom" >> "$out_file"
        count=$((count + 1))
        if [ "$count" -ge "$CANDIDATE_LIMIT" ]; then
            break
        fi
    done < "$raw_file"
}

# ==============================================================================
# Optional High-Risk Subnet Neighbor SAN Sampler (SCAN_SUBNET=1 only)
# ==============================================================================
scan_subnet_candidates() {
    log_warn "======================================================================"
    log_warn "SCAN_SUBNET=1 ENABLED: Probing /24 neighbor IPs may trigger provider"
    log_warn "Abuse/TOS warnings (e.g. Hetzner/OVH/Netcup). Sampling <=15 random IPs"
    log_warn "at low speed only. Use at your own risk!"
    log_warn "======================================================================"

    if [ "$HAS_IPV4" -ne 1 ]; then
        log_warn "SCAN_SUBNET skipped: no public IPv4 detected."
        return 0
    fi

    local my_ip=""
    local url=""
    for url in "https://api.ipify.org" "https://ifconfig.co/ip" "https://ipinfo.io/ip"; do
        my_ip="$(curl -4 -fsSL --max-time 3 --connect-timeout 2 "$url" 2>/dev/null | tr -d ' \t\r\n' || true)"
        if _parse_ipv4_octets "$my_ip"; then
            break
        fi
        my_ip=""
    done

    if [ -z "$my_ip" ]; then
        log_warn "SCAN_SUBNET skipped: unable to determine public IPv4."
        return 0
    fi

    if is_private_ip "$my_ip" || is_cloudflare_ip "$my_ip"; then
        log_warn "SCAN_SUBNET skipped: IP ${my_ip} is private/CGNAT/Cloudflare."
        return 0
    fi

    # Basic residential / broadband org heuristic check
    local org_info
    org_info="$(curl -4 -fsSL --max-time 3 "https://ipinfo.io/org" 2>/dev/null | tr 'A-Z' 'a-z' || true)"
    case "$org_info" in
        *residential*|*broadband*|*cable*|*dsl*|*pppoe*|*mobile*|*wireless*|*comcast*|*charter*|*verizon\ wireless*)
            log_warn "SCAN_SUBNET skipped: detected likely residential/broadband ISP (${org_info})."
            return 0
            ;;
    esac

    _parse_ipv4_octets "$my_ip" || return 0
    local prefix="${_IP_O1}.${_IP_O2}.${_IP_O3}"
    local self_last="$_IP_O4"

    # Generate up to 15 unique random host octets in 1..254 (excluding self_last) via POSIX awk
    local seed
    seed="$(date -u +%s)"
    local hosts
    hosts="$(awk -v s="$seed" -v me="$self_last" '
        BEGIN {
            srand(s + 1337)
            c = 0; tries = 0
            while (c < 15 && tries < 200) {
                tries++
                h = int(rand() * 254) + 1
                if (h == me || (h in seen)) continue
                seen[h] = 1
                print h
                c++
            }
        }
    ')"

    local h target_ip san_out dom
    for h in $hosts; do
        target_ip="${prefix}.${h}"
        san_out="$(run_with_timeout 2 openssl s_client -4 -connect "${target_ip}:443" </dev/null 2>/dev/null \
            | openssl x509 -noout -ext subjectAltName 2>/dev/null || true)"
        [ -z "$san_out" ] && continue

        printf '%s\n' "$san_out" | tr ',' '\n' | sed -n 's/^[[:space:]]*DNS://p' | tr -d ' \t\r' | tr 'A-Z' 'a-z' \
        | while IFS= read -r dom; do
            [ -z "$dom" ] && continue
            case "$dom" in
                *\*.*) continue ;;
                *hiddify*|*x-ui*|*3x-ui*|*v2ray*|*xray*|*sing-box*|*singbox*|*trojan*|*vless*|*vmess*|*hy2*|*hysteria*|*reality*|*panel*|*proxy*|*vpn*|*clash*)
                    continue
                    ;;
            esac
            is_valid_domain "$dom" || continue
            is_blacklisted "$dom" "$LOADED_BLACKLIST_FILE" && continue
            printf '%s\n' "$dom"
        done
    done
}

# ==============================================================================
# Live Hard-Validation Domain Prober
# ==============================================================================

# _registrable_root <lowercase_domain>
# Extracts approximate eTLD+1 for cross-domain redirect checks.
_registrable_root() {
    local d="${1%.}"
    awk -v dom="$d" '
        BEGIN {
            n = split(dom, p, /\./)
            if (n <= 2) { print dom; exit }
            t2 = p[n-1] "." p[n]
            if (t2 ~ /^(co|ac|ne|or|go|ed|gr|lg)\.(jp|uk|kr|nz|za|il|id|th)$/) {
                print p[n-2] "." t2
            } else if (t2 ~ /^(com|edu|gov|org|net)\.(hk|sg|my|au|tw|cn|br|mx|tr|ua|vn|ph)$/) {
                print p[n-2] "." t2
            } else {
                print t2
            }
        }
    '
}

# _extract_url_host <url>
_extract_url_host() {
    local u="$1"
    case "$u" in
        http://*|https://*)
            u="${u#*://}"
            u="${u%%/*}"
            u="${u%%\?*}"
            u="${u%%#*}"
            # Strip optional port (preserve IPv6 brackets if any)
            case "$u" in
                \[*\]:*) u="${u%]:*}]" ;;
                \[*\]) ;;
                *:*) u="${u%%:*}" ;;
            esac
            printf '%s\n' "$u" | tr 'A-Z' 'a-z'
            ;;
        *)
            # Relative redirect (same host)
            printf '%s\n' ""
            ;;
    esac
}

# _run_openssl_probe <domain> <out_file> <use_mlkem:0|1>
_run_openssl_probe() {
    local domain="$1"
    local tls_out="$2"
    local use_mlkem="$3"

    # Build POSIX argument list safely (no bash array needed)
    set -- s_client "$IP_FAMILY_FLAG" -connect "${domain}:443" -servername "$domain" -tls1_3 -alpn h2
    if [ "$OPENSSL_HAS_GROUPS" -eq 1 ]; then
        if [ "$use_mlkem" -eq 1 ] && [ "$OPENSSL_HAS_MLKEM" -eq 1 ]; then
            set -- "$@" -groups X25519MLKEM768:X25519
        else
            set -- "$@" -groups X25519
        fi
    fi
    if [ "$OPENSSL_HAS_VERIFY_HOST" -eq 1 ]; then
        set -- "$@" -verify_hostname "$domain"
    fi
    if [ "$OPENSSL_HAS_VERIFY_ERR" -eq 1 ]; then
        set -- "$@" -verify_return_error
    fi

    run_with_timeout "$PROBE_TIMEOUT" openssl "$@" </dev/null >"$tls_out" 2>&1
}

# probe_single_domain <domain> <result_file> <job_dir>
# Writes single pipe-delimited line to <result_file> ONLY if all hard checks pass:
#   SCORE|RTT_MS|DOMAIN|CDN|KEX|HTTP_CODE|CERT_DAYS|REMOTE_IP
probe_single_domain() {
    local domain="$1"
    local result_file="$2"
    local job_dir="$3"

    mkdir -p "$job_dir"
    local hdr_file="$job_dir/headers.txt"
    local tls_out="$job_dir/tls.txt"
    local cert_pem="$job_dir/cert.pem"

    # 1. Domain & blacklist pre-check
    is_valid_domain "$domain" || { rm -rf "$job_dir"; return 1; }
    if is_blacklisted "$domain" "$LOADED_BLACKLIST_FILE"; then
        rm -rf "$job_dir"
        return 1
    fi

    # 2. Pre-resolve IP check if getent is available (avoid sending probes to private IPs)
    if command -v getent >/dev/null 2>&1; then
        local pre_ip=""
        if [ "$IP_FAMILY_FLAG" = "-6" ]; then
            pre_ip="$(getent ahostsv6 "$domain" 2>/dev/null | awk 'NR==1{print $1}' || true)"
        else
            pre_ip="$(getent ahostsv4 "$domain" 2>/dev/null | awk 'NR==1{print $1}' || true)"
        fi
        if [ -n "$pre_ip" ] && is_private_ip "$pre_ip"; then
            rm -rf "$job_dir"
            return 1
        fi
    fi

    # 3. Direct HTTP(S) probe via curl (--noproxy '*' guarantees real remote IP & direct RTT)
    local curl_meta=""
    set -- --noproxy '*' "$IP_FAMILY_FLAG" -sS -I --max-time "$PROBE_TIMEOUT" --connect-timeout "$PROBE_TIMEOUT"
    [ "$CURL_HAS_TLS13" -eq 1 ] && set -- "$@" --tlsv1.3
    [ "$CURL_HAS_HTTP2" -eq 1 ] && set -- "$@" --http2
    set -- "$@" -D "$hdr_file" -o /dev/null -w '%{remote_ip}|%{http_code}|%{time_appconnect}|%{redirect_url}' "https://${domain}/"

    curl_meta="$(curl "$@" 2>/dev/null || true)"
    [ -n "$curl_meta" ] || { rm -rf "$job_dir"; return 1; }

    local remote_ip http_code time_appconnect redirect_url
    remote_ip="$(printf '%s' "$curl_meta" | cut -d'|' -f1)"
    http_code="$(printf '%s' "$curl_meta" | cut -d'|' -f2)"
    time_appconnect="$(printf '%s' "$curl_meta" | cut -d'|' -f3)"
    redirect_url="$(printf '%s' "$curl_meta" | cut -d'|' -f4-)"

    # Fallback to classical X25519 curve if OpenSSL 3.5+ MLKEM ClientHello was dropped by middlebox
    if [ "${http_code:-000}" = "000" ] && [ "$CURL_HAS_CURVES" -eq 1 ]; then
        set -- --noproxy '*' "$IP_FAMILY_FLAG" -sS -I --max-time "$PROBE_TIMEOUT" --connect-timeout "$PROBE_TIMEOUT" --curves X25519
        [ "$CURL_HAS_TLS13" -eq 1 ] && set -- "$@" --tlsv1.3
        [ "$CURL_HAS_HTTP2" -eq 1 ] && set -- "$@" --http2
        set -- "$@" -D "$hdr_file" -o /dev/null -w '%{remote_ip}|%{http_code}|%{time_appconnect}|%{redirect_url}' "https://${domain}/"
        curl_meta="$(curl "$@" 2>/dev/null || true)"
        if [ -n "$curl_meta" ]; then
            remote_ip="$(printf '%s' "$curl_meta" | cut -d'|' -f1)"
            http_code="$(printf '%s' "$curl_meta" | cut -d'|' -f2)"
            time_appconnect="$(printf '%s' "$curl_meta" | cut -d'|' -f3)"
            redirect_url="$(printf '%s' "$curl_meta" | cut -d'|' -f4-)"
        fi
    fi

    # Retry with lightweight ranged GET if server rejects HEAD with 405/501
    if [ "$http_code" = "405" ] || [ "$http_code" = "501" ]; then
        set -- --noproxy '*' "$IP_FAMILY_FLAG" -sS --max-time "$PROBE_TIMEOUT" --connect-timeout "$PROBE_TIMEOUT" -H "Range: bytes=0-0"
        [ "$CURL_HAS_TLS13" -eq 1 ] && set -- "$@" --tlsv1.3
        [ "$CURL_HAS_HTTP2" -eq 1 ] && set -- "$@" --http2
        set -- "$@" -D "$hdr_file" -o /dev/null -w '%{remote_ip}|%{http_code}|%{time_appconnect}|%{redirect_url}' "https://${domain}/"
        curl_meta="$(curl "$@" 2>/dev/null || true)"
        if [ -n "$curl_meta" ]; then
            remote_ip="$(printf '%s' "$curl_meta" | cut -d'|' -f1)"
            http_code="$(printf '%s' "$curl_meta" | cut -d'|' -f2)"
            time_appconnect="$(printf '%s' "$curl_meta" | cut -d'|' -f3)"
            redirect_url="$(printf '%s' "$curl_meta" | cut -d'|' -f4-)"
        fi
    fi

    # Reject empty IP, private IP, HTTP 000, or zero TLS handshake time
    [ -n "$remote_ip" ] || { rm -rf "$job_dir"; return 1; }
    if is_private_ip "$remote_ip"; then
        rm -rf "$job_dir"
        return 1
    fi
    case "$http_code" in
        [1-5][0-9][0-9]) ;;
        *) rm -rf "$job_dir"; return 1 ;;
    esac

    local rtt_ms
    rtt_ms="$(awk -v t="${time_appconnect:-0}" 'BEGIN { v = int((t + 0) * 1000 + 0.5); printf "%d\n", v }')"
    if [ "$rtt_ms" -le 0 ]; then
        rm -rf "$job_dir"
        return 1
    fi

    # Reject cross-registrable-domain redirects (301/302/307/308)
    if [ "$http_code" = "301" ] || [ "$http_code" = "302" ] || [ "$http_code" = "307" ] || [ "$http_code" = "308" ]; then
        if [ -n "$redirect_url" ]; then
            local redir_host
            redir_host="$(_extract_url_host "$redirect_url")"
            if [ -n "$redir_host" ] && [ "$redir_host" != "$domain" ]; then
                local src_root dst_root
                src_root="$(_registrable_root "$domain")"
                dst_root="$(_registrable_root "$redir_host")"
                if [ "$src_root" != "$dst_root" ]; then
                    rm -rf "$job_dir"
                    return 1
                fi
            fi
        fi
    fi

    # 4. CDN detection (Cloudflare CIDR + HTTP headers)
    local cdn_type
    cdn_type="$(detect_cdn_from_headers "$hdr_file")"
    if is_cloudflare_ip "$remote_ip"; then
        cdn_type="cloudflare"
    fi
    if [ "${STRICT_NO_CF:-0}" = "1" ] && [ "$cdn_type" = "cloudflare" ]; then
        rm -rf "$job_dir"
        return 1
    fi

    # 5. OpenSSL TLS 1.3 + ALPN h2 + KEX + Certificate verification
    if [ "$OPENSSL_HAS_MLKEM" -eq 1 ]; then
        _run_openssl_probe "$domain" "$tls_out" 1 || true
        # Fallback to pure X25519 if PQ ClientHello failed on older middlebox
        if ! grep -q -- '-----BEGIN CERTIFICATE-----' "$tls_out" 2>/dev/null; then
            _run_openssl_probe "$domain" "$tls_out" 0 || true
        fi
    else
        _run_openssl_probe "$domain" "$tls_out" 0 || true
    fi

    # Verify leaf certificate exists, TLSv1.3 negotiated, cipher active, ALPN h2, verify ok
    grep -q -- '-----BEGIN CERTIFICATE-----' "$tls_out" 2>/dev/null || { rm -rf "$job_dir"; return 1; }
    grep -Eq 'Protocol[[:space:]]*:[[:space:]]*TLSv1\.3' "$tls_out" 2>/dev/null || { rm -rf "$job_dir"; return 1; }
    if grep -q 'Cipher is (NONE)' "$tls_out" 2>/dev/null; then
        rm -rf "$job_dir"
        return 1
    fi
    grep -Eq 'ALPN protocol:[[:space:]]*h2([[:space:]]|$)' "$tls_out" 2>/dev/null || { rm -rf "$job_dir"; return 1; }
    grep -q 'Verify return code: 0 (ok)' "$tls_out" 2>/dev/null || { rm -rf "$job_dir"; return 1; }

    # Extract negotiated KEX (compatible with OpenSSL 1.1.1 / 3.0 / 3.2 / 3.5)
    local kex
    kex="$(awk '
        /Negotiated TLS1\.3 group[[:space:]]*:|Peer Temp Key[[:space:]]*:|Server Temp Key[[:space:]]*:/ {
            sub(/^[^:]*:[[:space:]]*/, "")
            sub(/,.*$/, "")
            gsub(/[[:space:]]+/, "")
            if ($0 != "" && $0 != "<NULL>") { print $0; exit }
        }
    ' "$tls_out")"

    case "$(printf '%s' "$kex" | tr 'A-Z' 'a-z')" in
        *x25519*) ;;
        *) rm -rf "$job_dir"; return 1 ;;
    esac

    # Extract leaf certificate (first PEM block only)
    awk '
        /-----BEGIN CERTIFICATE-----/ { cap = 1 }
        cap { print }
        /-----END CERTIFICATE-----/ { if (cap) exit }
    ' "$tls_out" > "$cert_pem"

    # Hard gate: certificate must remain valid for > 30 days (2592000s)
    if ! openssl x509 -in "$cert_pem" -checkend 2592000 -noout >/dev/null 2>&1; then
        rm -rf "$job_dir"
        return 1
    fi

    # Catch-all / shared-CDN / bogus wildcard cert anomaly check
    local cert_subj
    cert_subj="$(openssl x509 -in "$cert_pem" -noout -subject 2>/dev/null | tr 'A-Z' 'a-z' || true)"
    case "$cert_subj" in
        *sni.cloudflaressl.com*|*cloudflaressl.com*)
            cdn_type="cloudflare"
            if [ "${STRICT_NO_CF:-0}" = "1" ]; then
                rm -rf "$job_dir"
                return 1
            fi
            ;;
        *cn=\*,*|*cn=\*$*)
            rm -rf "$job_dir"
            return 1
            ;;
    esac

    local not_after cert_days
    not_after="$(openssl x509 -in "$cert_pem" -noout -enddate 2>/dev/null || true)"
    cert_days="$(cert_days_remaining "$not_after" 2>/dev/null || echo -1)"
    if [ "$cert_days" -lt 30 ]; then
        rm -rf "$job_dir"
        return 1
    fi

    # 6. Compute weighted score and emit result
    local score
    score="$(compute_score "$rtt_ms" "$cdn_type" "$kex" "$http_code" "$cert_days")"

    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$score" "$rtt_ms" "$domain" "$cdn_type" "$kex" "$http_code" "$cert_days" "$remote_ip" \
        > "$result_file"

    rm -rf "$job_dir"
    return 0
}

# run_probes_fifo <candidates_file> <sorted_results_file>
# Strictly bounds concurrency to MAX_JOBS using a FIFO token bucket (no wait -n).
run_probes_fifo() {
    local candidates_file="$1"
    local sorted_out="$2"
    local results_dir="$WORK_DIR/results"
    mkdir -p "$results_dir"

    local jobs="$MAX_JOBS"
    case "$jobs" in
        *[!0-9]*|""|0) jobs=5 ;;
    esac

    local fifo="$WORK_DIR/token.fifo"
    mkfifo "$fifo"
    exec 3<>"$fifo"
    rm -f "$fifo"

    local i=0
    while [ "$i" -lt "$jobs" ]; do
        printf '\n' >&3
        i=$((i + 1))
    done

    local idx=0
    local domain=""
    local _tok=""
    while IFS= read -r domain || [ -n "$domain" ]; do
        [ -z "$domain" ] && continue
        IFS= read -r _tok <&3
        idx=$((idx + 1))
        (
            probe_single_domain "$domain" "$results_dir/${idx}.res" "$WORK_DIR/job_${idx}" || true
            printf '\n' >&3
        ) &
    done < "$candidates_file"

    wait
    exec 3>&-
    exec 3<&-

    : > "$sorted_out"
    local f
    for f in "$results_dir"/*.res; do
        [ -f "$f" ] && cat "$f" >> "$sorted_out"
    done

    if [ -s "$sorted_out" ]; then
        sort -t'|' -k1,1nr -k2,2n -k3,3 "$sorted_out" > "${sorted_out}.sorted"
        mv -f "${sorted_out}.sorted" "$sorted_out"
    fi
}

print_top_table() {
    local sorted_file="$1"
    local top_n="${2:-5}"

    printf '\n'
    printf '%s\n' '=========================================================================================='
    printf ' %-5s %-32s %5s %8s  %-11s %-15s %4s %7s\n' \
        "Rank" "Domain" "Score" "RTT(ms)" "CDN" "KEX" "HTTP" "Cert(d)"
    printf '%s\n' '------------------------------------------------------------------------------------------'

    local rank=0
    local score rtt dom cdn kex code days rip
    while IFS='|' read -r score rtt dom cdn kex code days rip; do
        [ -z "$dom" ] && continue
        rank=$((rank + 1))
        if [ "$rank" -eq 1 ] && _is_tty; then
            printf '\033[1;32m #%-4d %-32s %5s %8s  %-11s %-15s %4s %7s\033[0m\n' \
                "$rank" "$dom" "$score" "$rtt" "$cdn" "$kex" "$code" "$days"
        else
            printf ' #%-4d %-32s %5s %8s  %-11s %-15s %4s %7s\n' \
                "$rank" "$dom" "$score" "$rtt" "$cdn" "$kex" "$code" "$days"
        fi
        [ "$rank" -ge "$top_n" ] && break
    done < "$sorted_file"

    printf '%s\n' '=========================================================================================='
    printf '\n'
}

# ==============================================================================
# Upstream Download, Patching, Dry-Run & Post-Install Hooks
# ==============================================================================
fetch_file_or_url() {
    local src="$1"
    local dst="$2"

    case "$src" in
        file://*)
            local p="${src#file://}"
            cp "$p" "$dst"
            ;;
        http://*|https://*)
            local req_url
            req_url="$(apply_gh_proxy "$src")"
            curl "$IP_FAMILY_FLAG" -fsSL --retry 2 --retry-delay 1 --max-time 30 "$req_url" -o "$dst"
            ;;
        *)
            if [ -r "$src" ]; then
                cp "$src" "$dst"
            else
                return 1
            fi
            ;;
    esac
}

run_hy2_post_hook() {
    local hy2_enabled=0
    if [ -f "$SINGBOX_PROTOCOLS" ] && grep -Eq '^ENABLE_HY2=true([[:space:]]|$)' "$SINGBOX_PROTOCOLS"; then
        hy2_enabled=1
    elif [ -f "$SINGBOX_CACHE" ] && grep -Eq '^ENABLE_HY2=true([[:space:]]|$)' "$SINGBOX_CACHE"; then
        hy2_enabled=1
    fi

    [ "$hy2_enabled" -eq 1 ] || return 0

    local run_hook=0
    case "$HY2_ACME" in
        1|true|yes)
            run_hook=1
            ;;
        0|false|no)
            log_info "HY2 detected (HY2_ACME=0). You can later enable a real ACME cert via hooks/hy2-acme.sh."
            return 0
            ;;
        ask)
            if [ "${NON_INTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ]; then
                printf '\n'
                log_info "Detected Hysteria 2 enabled (upstream default uses self-signed cert + insecure=1)."
                printf 'Run HY2 real-certificate ACME hook (hooks/hy2-acme.sh) now? [y/N]: ' >/dev/tty
                local ans=""
                IFS= read -r ans </dev/tty || ans=""
                case "$ans" in
                    y|Y|yes|YES) run_hook=1 ;;
                    *) log_info "Skipped HY2 ACME hook. Run hooks/hy2-acme.sh anytime later." ;;
                esac
            else
                log_info "HY2 detected in non-interactive mode (HY2_ACME=ask). Set HY2_ACME=1 to auto-run hooks/hy2-acme.sh."
            fi
            ;;
    esac

    [ "$run_hook" -eq 1 ] || return 0

    local hook_script=""
    if [ -n "${SCRIPT_DIR:-}" ] && [ -r "${SCRIPT_DIR}/hooks/hy2-acme.sh" ]; then
        hook_script="${SCRIPT_DIR}/hooks/hy2-acme.sh"
    elif [ -n "${HY2_HOOK_URL:-}" ]; then
        hook_script="$WORK_DIR/hy2-acme.sh"
        log_info "Fetching HY2 ACME hook from ${HY2_HOOK_URL}..."
        if ! fetch_file_or_url "$HY2_HOOK_URL" "$hook_script"; then
            log_warn "Failed to download HY2_HOOK_URL (${HY2_HOOK_URL}); skipping HY2 hook."
            return 0
        fi
        if ! bash -n "$hook_script" 2>/dev/null; then
            log_warn "Downloaded HY2 hook failed bash -n syntax check; skipping."
            return 0
        fi
    else
        log_warn "hooks/hy2-acme.sh not found locally and HY2_HOOK_URL is unset; skipping HY2 hook."
        return 0
    fi

    log_info "Invoking HY2 ACME hook: ${hook_script}"
    export SINGBOX_CONFIG SINGBOX_PROTOCOLS SINGBOX_CACHE NON_INTERACTIVE DRY_RUN
    if [ "${NON_INTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ]; then
        bash "$hook_script" </dev/tty
    else
        bash "$hook_script"
    fi
}

# ==============================================================================
# CLI Argument Parsing & Help
# ==============================================================================
usage() {
    cat <<'EOF'
Usage: deploy-sb-sni.sh [OPTIONS]

Single-file VPS Reality SNI optimizer & non-invasive upstream sing-box wrapper.

Options:
  --adapter <yyds|fscarmen|none>  Upstream installer adapter (default: yyds)
  --only-sni                      Probe & print Top N SNIs only, do not run installer
  --dry-run                       Probe + patch upstream + print diff -u & bash -n, no install
  --region <cc>                   Override GeoIP region (e.g. jp, sg, hk, uk, us, my, de)
  --pool-url <url|path>           Remote or local SNI pool JSON URL/path
  --fallback-only                 Skip remote pool fetch, use embedded fallback pool only
  --max-jobs <n>                  Concurrent probe jobs (default: 5)
  --timeout <sec>                 Per-domain probe timeout in seconds (default: 5)
  --limit <n>                     Max candidate domains to probe (default: 20)
  --top <n>                       Rows to display in Top N table (default: 5)
  --strict-no-cf                  Hard-eliminate Cloudflare-proxied candidates
  --upstream-url <url|path>       Custom upstream installer script URL or local file
  --gh-proxy <url>                GitHub mirror/proxy prefix (e.g. https://ghfast.top)
  --scan-subnet                   Enable high-risk /24 neighbor SAN sampling (<=15 IPs)
  --hy2-acme <ask|1|0>            Post-install HY2 ACME hook behavior (default: ask)
  --non-interactive               Disable /dev/tty prompts
  -h, --help                      Show this help message

Key Environment Variables:
  UPSTREAM_ADAPTER, ONLY_SNI, DRY_RUN, REGION, SNI_POOL_URL, SNI_FALLBACK_ONLY,
  MAX_JOBS, PROBE_TIMEOUT, CANDIDATE_LIMIT, TOP_N, STRICT_NO_CF, UPSTREAM_URL,
  GH_PROXY, SCAN_SUBNET, HY2_ACME, HY2_HOOK_URL, NON_INTERACTIVE,
  SINGBOX_CONFIG, SINGBOX_PROTOCOLS, SINGBOX_CACHE, SB_SNI_LIB_ONLY
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --adapter)
                UPSTREAM_ADAPTER="${2:?--adapter requires a value}"
                shift 2
                ;;
            --only-sni)
                ONLY_SNI=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --region)
                REGION="${2:?--region requires a value}"
                shift 2
                ;;
            --pool-url)
                SNI_POOL_URL="${2:?--pool-url requires a value}"
                shift 2
                ;;
            --fallback-only)
                SNI_FALLBACK_ONLY=1
                shift
                ;;
            --max-jobs)
                MAX_JOBS="${2:?--max-jobs requires a value}"
                shift 2
                ;;
            --timeout)
                PROBE_TIMEOUT="${2:?--timeout requires a value}"
                shift 2
                ;;
            --limit)
                CANDIDATE_LIMIT="${2:?--limit requires a value}"
                shift 2
                ;;
            --top)
                TOP_N="${2:?--top requires a value}"
                shift 2
                ;;
            --strict-no-cf)
                STRICT_NO_CF=1
                shift
                ;;
            --upstream-url)
                UPSTREAM_URL="${2:?--upstream-url requires a value}"
                shift 2
                ;;
            --gh-proxy)
                GH_PROXY="${2:?--gh-proxy requires a value}"
                shift 2
                ;;
            --scan-subnet)
                SCAN_SUBNET=1
                shift
                ;;
            --hy2-acme)
                HY2_ACME="${2:?--hy2-acme requires a value}"
                shift 2
                ;;
            --non-interactive)
                NON_INTERACTIVE=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_err "Unknown option: $1 (use --help for usage)"
                exit 1
                ;;
        esac
    done
}

# ==============================================================================
# Main Entrypoint
# ==============================================================================
main() {
    set -u
    if [ -n "${BASH_VERSION:-}" ]; then
        set -o pipefail
    fi

    parse_args "$@"

    case "$UPSTREAM_ADAPTER" in
        yyds|fscarmen|none) ;;
        *)
            log_err "Unsupported UPSTREAM_ADAPTER='${UPSTREAM_ADAPTER}' (expected: yyds | fscarmen | none)"
            exit 1
            ;;
    esac

    # Resolve script directory safely (read-only mount friendly)
    if [ -f "$0" ]; then
        SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || printf '')"
    fi

    ensure_dependencies || exit 1

    WORK_DIR="$(mktemp -d /tmp/sb-sni.XXXXXX)"
    trap cleanup EXIT INT TERM

    detect_timeout_cmd
    detect_openssl_caps
    detect_curl_caps
    detect_ip_stack

    local detected_region
    detected_region="$(detect_region)"

    log_info "Environment: region=${detected_region}, stack=$([ "$HAS_IPV4" -eq 1 ] && [ "$HAS_IPV6" -eq 1 ] && printf 'dual(prefer -4)' || ([ "$HAS_IPV6" -eq 1 ] && printf 'ipv6-only(-6)' || printf 'ipv4(-4)')), timeout=${TIMEOUT_STYLE}, mlkem768=${OPENSSL_HAS_MLKEM}"

    if [ "$HAS_IPV4" -eq 0 ] && [ "$HAS_IPV6" -eq 1 ]; then
        log_warn "Pure IPv6 environment detected: when upstream yyds prompts for CUSTOM_IP, enter your VPS public IPv6 (or domain) to avoid empty/broken client links."
    fi

    # Load SNI pool & blacklist
    local pool_json="$WORK_DIR/sni-pool.json"
    local bl_file="$WORK_DIR/blacklist.txt"
    local candidates_file="$WORK_DIR/candidates.txt"
    local sorted_results="$WORK_DIR/results.sorted"

    load_pool_json "$pool_json"
    prepare_blacklist_file "$pool_json" "$bl_file"
    extract_candidates "$pool_json" "$detected_region" "$candidates_file"

    local cand_count
    cand_count="$(wc -l < "$candidates_file" | tr -d ' ')"
    if [ "$cand_count" -eq 0 ]; then
        log_err "No valid non-blacklisted SNI candidates found for region '${detected_region}'."
        exit 1
    fi

    log_info "Probing ${cand_count} candidates (MAX_JOBS=${MAX_JOBS}, PROBE_TIMEOUT=${PROBE_TIMEOUT}s, STRICT_NO_CF=${STRICT_NO_CF})..."
    run_probes_fifo "$candidates_file" "$sorted_results"

    local pass_count
    pass_count="$(wc -l < "$sorted_results" | tr -d ' ')"
    if [ "$pass_count" -eq 0 ]; then
        log_err "0/${cand_count} candidates passed TLSv1.3 + ALPN h2 + X25519 + valid cert (>30d) hard checks."
        log_err "Check outbound port 443 connectivity, CA certificates, or try relaxing STRICT_NO_CF=0 / raising PROBE_TIMEOUT."
        exit 1
    fi

    log_ok "Probing complete: ${pass_count}/${cand_count} candidates passed all hard checks."
    print_top_table "$sorted_results" "$TOP_N"

    local best_sni
    best_sni="$(head -n 1 "$sorted_results" | cut -d'|' -f3)"
    log_ok "Recommended Top 1 SNI: ${best_sni}"

    if [ "${ONLY_SNI:-0}" = "1" ] || [ "$UPSTREAM_ADAPTER" = "none" ]; then
        printf 'BEST_SNI=%s\n' "$best_sni"
        return 0
    fi

    # Select upstream URL
    local target_url="$UPSTREAM_URL"
    if [ -z "$target_url" ]; then
        if [ "$UPSTREAM_ADAPTER" = "yyds" ]; then
            target_url="$DEFAULT_YYDS_URL"
        else
            target_url="$DEFAULT_FSCARMEN_URL"
        fi
    fi

    local raw_upstream="$WORK_DIR/upstream.raw.sh"
    local patched_upstream="$WORK_DIR/upstream.patched.sh"

    log_info "Fetching upstream (${UPSTREAM_ADAPTER}) from: ${target_url}"
    if ! fetch_file_or_url "$target_url" "$raw_upstream"; then
        log_err "Failed to download upstream installer from ${target_url} (tip: set GH_PROXY if GitHub is slow/blocked)."
        exit 1
    fi

    if [ "$UPSTREAM_ADAPTER" = "yyds" ]; then
        patch_yyds_script "$raw_upstream" "$patched_upstream" "$best_sni" || exit 1
    else
        log_warn "fscarmen adapter notice: TLS_SERVER_DEFAULT=${best_sni} may be shared by both Reality and fscarmen's self-signed cert. For strict protocol isolation (Reality vs HY2/TUIC), prefer UPSTREAM_ADAPTER=yyds with hooks/hy2-acme.sh or enable Reality only."
        patch_fscarmen_script "$raw_upstream" "$patched_upstream" "$best_sni" || exit 1
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_info "[DRY-RUN] Previewing upstream patch diff (no system modifications performed):"
        if command -v diff >/dev/null 2>&1; then
            diff -u "$raw_upstream" "$patched_upstream" || true
        else
            log_warn "diff utility not installed; printing patched lines matching '${best_sni}':"
            grep -nF "$best_sni" "$patched_upstream" || true
        fi
        bash -n "$patched_upstream"
        log_ok "[DRY-RUN] bash -n check: PASS"
        log_ok "[DRY-RUN] Adapter=${UPSTREAM_ADAPTER}, Selected SNI=${best_sni}. Clean exit."
        return 0
    fi

    # Execute patched upstream installer
    log_info "Launching patched upstream installer (${UPSTREAM_ADAPTER})..."
    if [ "$UPSTREAM_ADAPTER" = "yyds" ]; then
        log_info "Tip: Press Enter at the Reality SNI prompt to use Top 1 (${best_sni}), or type any other Top 2..${TOP_N} domain above."
    fi

    if [ "${NON_INTERACTIVE:-0}" != "1" ] && [ -r /dev/tty ]; then
        bash "$patched_upstream" </dev/tty
    else
        bash "$patched_upstream"
    fi

    # Post-install hooks for yyds
    if [ "$UPSTREAM_ADAPTER" = "yyds" ]; then
        fix_yyds_anytls_cache "$SINGBOX_CONFIG" "$SINGBOX_CACHE" "$SINGBOX_PROTOCOLS"
        run_hy2_post_hook
    fi

    return 0
}

# shellcheck disable=SC3054
if [ -z "${BASH_VERSION:-}" ]; then
    if [ "${SB_SNI_LIB_ONLY:-0}" != "1" ]; then main "$@"; fi
elif [ "${BASH_SOURCE[0]:-$0}" = "$0" ] && [ "${SB_SNI_LIB_ONLY:-0}" != "1" ]; then
    main "$@"
fi
