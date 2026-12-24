#!/usr/bin/env bash
# ==============================================================================
# check-cn-sni.sh - Mainland China Direct SNI Clean-Pool Probe & Publisher
# ==============================================================================
# Designed for 24/7 mainland China hosts / Linux NAS (zero Python dependency;
# compatible with Alpine BusyBox, Debian, Ubuntu, RedHat, and Bash 3.2-5.x).
#
# Environment Variables:
#   SEED_FILE       Path to seed pools JSON      (default: ./pools/seed-pools.json)
#   BLACKLIST_FILE  Path to blacklist rules file (default: ./pools/blacklist.txt)
#   OUTPUT_FILE     Path to output pools JSON    (default: ./pools/sni-pools.json)
#   MAX_JOBS        Max concurrent probes        (default: 8)
#   PROBE_TIMEOUT   Per-probe timeout in seconds (default: 5)
#   TTL_HOURS       Pool validity TTL in hours   (default: 72)
#   MIN_PASS_RATIO  Circuit breaker min ratio    (default: 0.20)
#   MIN_TOTAL_PASS  Circuit breaker min count    (default: 10)
#   PROBE_SOURCE    Probe source label           (default: cn-direct)
#   PUBLISH_MODE    none | copy | git            (default: none)
#   PUBLISH_DIR     Target dir for copy mode     (default: "")
#   EXCLUDE_CF      Exclude Cloudflare sites 0/1 (default: 1)
#   DRY_RUN         0=write output, 1=preview    (default: 0)
#   SB_SNI_LIB_ONLY 1=source functions only      (default: 0)
# ==============================================================================

set -u

SEED_FILE="${SEED_FILE:-./pools/seed-pools.json}"
BLACKLIST_FILE="${BLACKLIST_FILE:-./pools/blacklist.txt}"
OUTPUT_FILE="${OUTPUT_FILE:-./pools/sni-pools.json}"
MAX_JOBS="${MAX_JOBS:-8}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-5}"
TTL_HOURS="${TTL_HOURS:-72}"
MIN_PASS_RATIO="${MIN_PASS_RATIO:-0.20}"
MIN_TOTAL_PASS="${MIN_TOTAL_PASS:-10}"
PROBE_SOURCE="${PROBE_SOURCE:-cn-direct}"
PUBLISH_MODE="${PUBLISH_MODE:-none}"
PUBLISH_DIR="${PUBLISH_DIR:-}"
EXCLUDE_CF="${EXCLUDE_CF:-1}"
DRY_RUN="${DRY_RUN:-0}"
SB_SNI_LIB_ONLY="${SB_SNI_LIB_ONLY:-0}"

TIMEOUT_STYLE="none"
OPENSSL_GROUPS=""
WORK_DIR=""
TMP_OUT_FILE=""
TMP_PUB_FILE=""

# ------------------------------------------------------------------------------
# Logging Helpers
# ------------------------------------------------------------------------------
log_info() {
  printf '[INFO] %s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

log_warn() {
  printf '[WARN] %s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

log_err() {
  printf '[ERROR] %s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

# ------------------------------------------------------------------------------
# Pure / Exported Validation & Helper Functions
# ------------------------------------------------------------------------------
to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

trim_ws() {
  printf '%s' "$1" | awk '{ gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, ""); print }'
}

is_valid_domain() {
  local raw="${1:-}"
  local d
  d="$(to_lower "$raw")"
  [ -n "$d" ] || return 1
  [ "${#d}" -le 253 ] || return 1
  case "$d" in
    *[^a-z0-9.-]*|.*|*.*.*..*|*-.*|*.-*|-*|*-|..) return 1 ;;
  esac
  # Must contain at least one dot and have valid labels (1..63 chars)
  printf '%s\n' "$d" | awk '
    BEGIN { ok = 1 }
    {
      n = split($0, parts, ".")
      if (n < 2) { ok = 0; exit }
      for (i = 1; i <= n; i++) {
        len = length(parts[i])
        if (len < 1 || len > 63) { ok = 0; exit }
        if (substr(parts[i], 1, 1) == "-" || substr(parts[i], len, 1) == "-") { ok = 0; exit }
      }
      # TLD should not be all digits
      if (parts[n] ~ /^[0-9]+$/) { ok = 0; exit }
    }
    END { exit (ok ? 0 : 1) }
  '
}

# is_blacklisted <domain> [blacklist_file]
# Returns 0 if the domain matches any blacklist rule, 1 otherwise.
is_blacklisted() {
  local raw_domain="${1:-}"
  local bl_file="${2:-${BLACKLIST_FILE:-./pools/blacklist.txt}}"

  [ -n "$raw_domain" ] || return 1
  [ -f "$bl_file" ] || return 1

  awk -v raw_dom="$raw_domain" '
    function ends_with_dot(str, suf,   ls, lf) {
      ls = length(str)
      lf = length(suf)
      return (ls > lf && substr(str, ls - lf) == ("." suf))
    }
    function glob_to_regex(pat,   i, ch, out) {
      out = "^"
      for (i = 1; i <= length(pat); i++) {
        ch = substr(pat, i, 1)
        if (ch == "*") {
          out = out ".*"
        } else if (index(".+?^$()[]{}|\\", ch) > 0) {
          out = out "\\" ch
        } else {
          out = out ch
        }
      }
      return out "$"
    }
    BEGIN {
      dom = tolower(raw_dom)
      sub(/\.$/, "", dom)
      if (dom == "") exit 1
    }
    {
      line = $0
      sub(/#.*/, "", line)
      gsub(/\r/, "", line)
      gsub(/^[ \t]+|[ \t]+$/, "", line)
      if (line == "") next
      rule = tolower(line)

      if (substr(rule, 1, 2) == "*.") {
        base = substr(rule, 3)
        if (base != "" && (dom == base || ends_with_dot(dom, base))) {
          found = 1
          exit 0
        }
      } else if (index(rule, "*") > 0) {
        if (dom ~ glob_to_regex(rule)) {
          found = 1
          exit 0
        }
      } else if (substr(rule, length(rule), 1) == ".") {
        if (index(dom, rule) == 1 || index(dom, "." rule) > 0) {
          found = 1
          exit 0
        }
      } else if (index(rule, ".") > 0) {
        if (dom == rule || ends_with_dot(dom, rule)) {
          found = 1
          exit 0
        }
      } else {
        if (index(dom, rule) > 0) {
          found = 1
          exit 0
        }
      }
    }
    END {
      exit (found ? 0 : 1)
    }
  ' "$bl_file"
}

# should_circuit_break <seed_total> <passed_total> <min_pass_ratio> <min_total_pass>
# Returns 0 when circuit break MUST trigger (unsafe to overwrite output),
# returns 1 when probe results are healthy and safe to publish.
should_circuit_break() {
  local seed_total="${1:-0}"
  local passed_total="${2:-0}"
  local min_pass_ratio="${3:-0.20}"
  local min_total_pass="${4:-10}"

  # Fail safe on non-numeric or invalid inputs
  case "$seed_total" in ''|*[!0-9]*) return 0 ;; esac
  case "$passed_total" in ''|*[!0-9]*) return 0 ;; esac
  case "$min_total_pass" in ''|*[!0-9]*) return 0 ;; esac

  if [ "$seed_total" -le 0 ]; then
    return 0
  fi

  if [ "$passed_total" -lt "$min_total_pass" ]; then
    return 0
  fi

  if awk -v s="$seed_total" -v p="$passed_total" -v r="$min_pass_ratio" '
    BEGIN {
      if (r !~ /^[0-9]*\.?[0-9]+$/) exit 0
      if (s <= 0) exit 0
      ratio = p / s
      if ((ratio + 1e-12) < (r + 0)) exit 0
      exit 1
    }
  '; then
    return 0
  fi

  return 1
}

is_cloudflare_ip() {
  local ip="${1:-}"
  [ -n "$ip" ] || return 1

  # Check IPv6 Cloudflare prefixes (2606:4700::/32, 2400:cb00::/32, etc.)
  case "$(to_lower "$ip")" in
    2606:4700:*|2400:cb00:*|2803:f800:*|2405:b500:*|2405:8100:*|2a06:98c[01]:*|2c0f:f248:*)
      return 0
      ;;
  esac

  # Check IPv4 Cloudflare published CIDRs via pure POSIX awk bit-range check
  printf '%s\n' "$ip" | awk -F'.' '
    function to_int(a, b, c, d) {
      return (((a * 256 + b) * 256 + c) * 256 + d)
    }
    function in_cidr(v, a, b, c, d, prefix,   net, size) {
      net = to_int(a, b, c, d)
      size = 2 ^ (32 - prefix)
      return (v >= net && v < (net + size))
    }
    NF == 4 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
      if ($1 > 255 || $2 > 255 || $3 > 255 || $4 > 255) exit 1
      v = to_int($1, $2, $3, $4)
      if (in_cidr(v, 173, 245, 48, 0, 20) ||
          in_cidr(v, 103, 21, 244, 0, 22) ||
          in_cidr(v, 103, 22, 200, 0, 22) ||
          in_cidr(v, 103, 31, 4, 0, 22) ||
          in_cidr(v, 141, 101, 64, 0, 18) ||
          in_cidr(v, 108, 162, 192, 0, 18) ||
          in_cidr(v, 190, 93, 240, 0, 20) ||
          in_cidr(v, 188, 114, 96, 0, 20) ||
          in_cidr(v, 197, 234, 240, 0, 22) ||
          in_cidr(v, 198, 41, 128, 0, 17) ||
          in_cidr(v, 162, 158, 0, 0, 15) ||
          in_cidr(v, 104, 16, 0, 0, 13) ||
          in_cidr(v, 104, 24, 0, 0, 14) ||
          in_cidr(v, 172, 64, 0, 0, 13) ||
          in_cidr(v, 131, 0, 72, 0, 22)) {
        exit 0
      }
      exit 1
    }
    { exit 1 }
  '
}

detect_cdn_from_headers() {
  local src="${1:-}"
  local headers=""
  if [ -n "$src" ] && [ -f "$src" ]; then
    headers="$(tr -d '\r' < "$src")"
  elif [ -n "$src" ]; then
    headers="$(printf '%s' "$src" | tr -d '\r')"
  else
    headers="$(tr -d '\r')"
  fi

  local lower_hdr
  lower_hdr="$(printf '%s\n' "$headers" | tr '[:upper:]' '[:lower:]')"

  if printf '%s\n' "$lower_hdr" | grep -qE '^(cf-ray:|cf-cache-status:|server:[[:space:]]*cloudflare)'; then
    printf 'cloudflare\n'
  elif printf '%s\n' "$lower_hdr" | grep -qE '^(x-amz-cf-id:|x-amz-cf-pop:|via:.*cloudfront|server:[[:space:]]*cloudfront)'; then
    printf 'cloudfront\n'
  elif printf '%s\n' "$lower_hdr" | grep -qE '^(x-fastly-request-id:|x-served-by:.*cache-|fastly-restarts:)'; then
    printf 'fastly\n'
  elif printf '%s\n' "$lower_hdr" | grep -qE '^(x-akamai-|akamai-grn:|server:[[:space:]]*akamaighost)'; then
    printf 'akamai\n'
  elif printf '%s\n' "$lower_hdr" | grep -qE '^(eo-log-uuid:|server:[[:space:]]*edgeone)'; then
    printf 'edgeone\n'
  else
    printf 'none\n'
  fi
}

# cert_days_remaining <not_after_str> [now_epoch]
# Pure POSIX awk Julian Day calculation (no GNU date -d dependency).
cert_days_remaining() {
  local raw="${1:-}"
  local now_epoch="${2:-}"
  raw="${raw#notAfter=}"
  if [ -z "$now_epoch" ]; then
    now_epoch="$(date -u +%s)"
  fi

  awk -v s="$raw" -v now="$now_epoch" '
    function month_num(m) {
      if (m == "Jan") return 1
      if (m == "Feb") return 2
      if (m == "Mar") return 3
      if (m == "Apr") return 4
      if (m == "May") return 5
      if (m == "Jun") return 6
      if (m == "Jul") return 7
      if (m == "Aug") return 8
      if (m == "Sep") return 9
      if (m == "Oct") return 10
      if (m == "Nov") return 11
      if (m == "Dec") return 12
      return 0
    }
    function days_from_civil(y, m, d,   era, yoe, doy, doe) {
      if (m <= 2) y -= 1
      era = int(y / 400)
      yoe = y - era * 400
      doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
      doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
      return era * 146097 + doe - 719468
    }
    BEGIN {
      gsub(/^[ \t]+|[ \t\r\n]+$/, "", s)
      n = split(s, f, /[ \t]+/)
      if (n < 4) { print -9999; exit 1 }
      mon = month_num(f[1])
      day = f[2] + 0
      split(f[3], t, ":")
      yr = f[4] + 0
      if (mon == 0 || day < 1 || day > 31 || yr < 1970) { print -9999; exit 1 }
      epoch = days_from_civil(yr, mon, day) * 86400 + (t[1] + 0) * 3600 + (t[2] + 0) * 60 + (t[3] + 0)
      diff = epoch - (now + 0)
      if (diff >= 0) {
        print int(diff / 86400)
      } else {
        print -int((-diff + 86399) / 86400)
      }
    }
  '
}

# Extract simple registrable suffix (last 2 labels, or last 3 for ccTLD like .co.jp/.edu.sg/.ac.uk)
extract_root_domain() {
  local d
  d="$(to_lower "${1:-}")"
  d="${d%.}"
  printf '%s\n' "$d" | awk -F'.' '
    {
      if (NF <= 2) { print $0; exit }
      last = $NF
      prev = $(NF - 1)
      if (length(last) == 2 && (prev == "co" || prev == "ac" || prev == "edu" || prev == "gov" || prev == "org" || prev == "net" || prev == "ad" || prev == "or" || prev == "ne" || prev == "com")) {
        print $(NF - 2) "." prev "." last
      } else {
        print prev "." last
      }
    }
  '
}

# ------------------------------------------------------------------------------
# Runtime Environment Setup & Capability Detection
# ------------------------------------------------------------------------------
clear_proxy_env() {
  local found=""
  local var val
  for var in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy; do
    eval "val=\${${var}:-}"
    if [ -n "$val" ]; then
      found="${found:+${found}, }${var}"
    fi
  done
  if [ -n "$found" ]; then
    log_warn "Detected proxy environment variable(s): ${found}; clearing to enforce mainland direct probe."
  fi
  unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy
}

check_transparent_proxy_hint() {
  local gw=""
  if command -v ip >/dev/null 2>&1; then
    gw="$(ip route show default 2>/dev/null | awk '/^default/ { print $3; exit }')"
  elif [ -r /proc/net/route ]; then
    gw="$(awk '$2 == "00000000" { print $3; exit }' /proc/net/route 2>/dev/null)"
  fi

  if [ -n "$gw" ]; then
    log_info "Default route gateway detected (${gw}); ensure this host bypasses any side-router/transparent proxy (OpenWrt/Mihomo/Clash/PassWall) for genuine CN-direct probe results."
  fi

  # Non-invasive check for local proxy listeners or TPROXY/REDIRECT hints
  if [ -n "${NO_PROXY:-}${no_proxy:-}" ]; then
    log_warn "NO_PROXY is set in environment; verify no transparent proxy intercepts port 443."
  fi
}

detect_timeout_cmd() {
  if ! command -v timeout >/dev/null 2>&1; then
    TIMEOUT_STYLE="none"
    return 0
  fi
  if timeout 1 true >/dev/null 2>&1; then
    TIMEOUT_STYLE="gnu"
  elif timeout -t 1 true >/dev/null 2>&1; then
    TIMEOUT_STYLE="busybox"
  else
    TIMEOUT_STYLE="none"
  fi
}

run_with_timeout() {
  local secs="$1"
  shift
  case "${TIMEOUT_STYLE:-none}" in
    gnu) timeout "$secs" "$@" ;;
    busybox) timeout -t "$secs" "$@" ;;
    *) "$@" ;;
  esac
}

detect_openssl_groups() {
  if openssl s_client -help 2>&1 | grep -q -- '-groups'; then
    if openssl list -tls-groups 2>/dev/null | grep -qi 'X25519MLKEM768' \
       || openssl list -kem-algorithms 2>/dev/null | grep -qi 'X25519MLKEM768'; then
      OPENSSL_GROUPS="X25519MLKEM768:X25519"
    else
      OPENSSL_GROUPS="X25519"
    fi
  else
    OPENSSL_GROUPS=""
  fi
}

check_dependencies() {
  local missing=""
  local cmd
  for cmd in curl openssl jq awk sed tr mktemp mkfifo; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing="${missing:+${missing} }${cmd}"
    fi
  done
  if [ -n "$missing" ]; then
    log_err "Missing required command(s): ${missing}"
    return 1
  fi
  return 0
}

# ------------------------------------------------------------------------------
# Single-Domain Probe
# Output format (tab-separated) on pass:
#   PASS\t<region>\t<category>\t<domain>\t<cn_rtt_ms>\t<http_code>\t<kex>\t<cdn>\t<cert_days>
# On failure:
#   FAIL\t<region>\t<category>\t<domain>\t<reason>
# ------------------------------------------------------------------------------
probe_domain() {
  local region="$1"
  local category="$2"
  local domain="$3"
  local s_out kex_raw kex not_after cert_days
  local hdr_file http_info curl_rc http_code appconnect remote_ip redirect_url
  local rtt_ms cdn src_root dst_host dst_root

  if ! is_valid_domain "$domain"; then
    printf 'FAIL\t%s\t%s\t%s\tinvalid_domain\n' "$region" "$category" "$domain"
    return 0
  fi

  if is_blacklisted "$domain" "$BLACKLIST_FILE"; then
    printf 'FAIL\t%s\t%s\t%s\tblacklisted\n' "$region" "$category" "$domain"
    return 0
  fi

  # 1. OpenSSL TLS 1.3 + ALPN h2 + X25519/X25519MLKEM768 + CA + cert >30d check
  if [ -n "$OPENSSL_GROUPS" ]; then
    s_out="$(run_with_timeout "$PROBE_TIMEOUT" openssl s_client \
      -connect "${domain}:443" \
      -servername "$domain" \
      -tls1_3 \
      -alpn h2 \
      -groups "$OPENSSL_GROUPS" \
      -verify_return_error \
      </dev/null 2>&1 || true)"
  else
    s_out="$(run_with_timeout "$PROBE_TIMEOUT" openssl s_client \
      -connect "${domain}:443" \
      -servername "$domain" \
      -tls1_3 \
      -alpn h2 \
      -verify_return_error \
      </dev/null 2>&1 || true)"
  fi

  if ! printf '%s\n' "$s_out" | grep -qE 'New,[[:space:]]*TLSv1\.3' \
     || ! printf '%s\n' "$s_out" | grep -q 'BEGIN CERTIFICATE'; then
    printf 'FAIL\t%s\t%s\t%s\tno_tls13\n' "$region" "$category" "$domain"
    return 0
  fi

  if ! printf '%s\n' "$s_out" | grep -qE 'ALPN protocol:[[:space:]]*h2([[:space:]]|$)'; then
    printf 'FAIL\t%s\t%s\t%s\tno_h2\n' "$region" "$category" "$domain"
    return 0
  fi

  # Compatible with OpenSSL <=3.1 ("Server Temp Key:"), 3.2+ ("Peer Temp Key:"), and 3.5+ PQ ("Negotiated TLS1.3 group:")
  kex_raw="$(printf '%s\n' "$s_out" | awk '
    /Server Temp Key[[:space:]]*:/ || /Peer Temp Key[[:space:]]*:/ || /Negotiated TLS1\.3 group[[:space:]]*:/ {
      sub(/^[^:]*:[[:space:]]*/, "")
      gsub(/\r/, "")
      print
      exit
    }
  ')"
  if ! printf '%s' "$kex_raw" | grep -qi 'X25519'; then
    printf 'FAIL\t%s\t%s\t%s\tno_x25519\n' "$region" "$category" "$domain"
    return 0
  fi
  if printf '%s' "$kex_raw" | grep -qi 'X25519MLKEM768'; then
    kex="X25519MLKEM768"
  else
    kex="X25519"
  fi

  if ! printf '%s\n' "$s_out" | grep -q 'Verify return code: 0 (ok)'; then
    printf 'FAIL\t%s\t%s\t%s\tca_verify_failed\n' "$region" "$category" "$domain"
    return 0
  fi

  # Hard gate: certificate valid for at least 30 days (2592000s), no date -d
  if ! printf '%s\n' "$s_out" | openssl x509 -checkend 2592000 -noout >/dev/null 2>&1; then
    printf 'FAIL\t%s\t%s\t%s\tcert_lt_30d\n' "$region" "$category" "$domain"
    return 0
  fi

  not_after="$(printf '%s\n' "$s_out" | openssl x509 -enddate -noout 2>/dev/null || true)"
  cert_days="$(cert_days_remaining "$not_after" 2>/dev/null || printf '30')"
  case "$cert_days" in
    ''|*[!0-9-]*) cert_days=30 ;;
  esac

  # 2. Direct curl probe (forced --noproxy '*') for RTT, HTTP code, RST/timeout, CDN, redirect
  hdr_file="$(mktemp "${WORK_DIR}/hdr.XXXXXX")"
  curl_rc=0
  http_info="$(curl --noproxy '*' -sS -I \
    -m "$PROBE_TIMEOUT" \
    --connect-timeout "$PROBE_TIMEOUT" \
    --tlsv1.3 \
    --http2 \
    -D "$hdr_file" \
    -o /dev/null \
    -w '%{http_code}|%{time_appconnect}|%{remote_ip}|%{redirect_url}' \
    "https://${domain}/" 2>/dev/null)" || curl_rc=$?

  if [ "$curl_rc" -ne 0 ]; then
    rm -f "$hdr_file"
    printf 'FAIL\t%s\t%s\t%s\tcurl_rc_%s\n' "$region" "$category" "$domain" "$curl_rc"
    return 0
  fi

  IFS='|' read -r http_code appconnect remote_ip redirect_url <<EOF
${http_info}
EOF

  case "$http_code" in
    [1-4][0-9][0-9]) ;;
    *)
      rm -f "$hdr_file"
      printf 'FAIL\t%s\t%s\t%s\tbad_http_%s\n' "$region" "$category" "$domain" "${http_code:-000}"
      return 0
      ;;
  esac

  rtt_ms="$(awk -v t="${appconnect:-0}" '
    BEGIN {
      v = t + 0
      if (v <= 0) { print 0; exit }
      ms = int(v * 1000 + 0.5)
      if (ms < 1) ms = 1
      print ms
    }
  ')"
  if [ "$rtt_ms" -le 0 ]; then
    rm -f "$hdr_file"
    printf 'FAIL\t%s\t%s\t%s\tzero_rtt\n' "$region" "$category" "$domain"
    return 0
  fi

  cdn="$(detect_cdn_from_headers "$hdr_file")"
  rm -f "$hdr_file"

  if [ "$cdn" = "none" ] && is_cloudflare_ip "$remote_ip"; then
    cdn="cloudflare"
  fi

  if [ "${EXCLUDE_CF:-1}" = "1" ] && [ "$cdn" = "cloudflare" ]; then
    printf 'FAIL\t%s\t%s\t%s\tcloudflare_cdn\n' "$region" "$category" "$domain"
    return 0
  fi

  # Reject cross-root-domain 3xx redirects
  if [ -n "$redirect_url" ]; then
    case "$http_code" in
      301|302|303|307|308)
        dst_host="$(printf '%s' "$redirect_url" | awk '
          {
            u = $0
            sub(/^https?:\/\//, "", u)
            sub(/[\/:?#].*$/, "", u)
            print tolower(u)
          }
        ')"
        if [ -n "$dst_host" ]; then
          src_root="$(extract_root_domain "$domain")"
          dst_root="$(extract_root_domain "$dst_host")"
          if [ "$src_root" != "$dst_root" ]; then
            printf 'FAIL\t%s\t%s\t%s\tcross_domain_redirect\n' "$region" "$category" "$domain"
            return 0
          fi
        fi
        ;;
    esac
  fi

  printf 'PASS\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$region" "$category" "$domain" "$rtt_ms" "$http_code" "$kex" "$cdn" "$cert_days"
  return 0
}

# ------------------------------------------------------------------------------
# Build Output JSON (Schema v1)
# ------------------------------------------------------------------------------
build_output_json() {
  local results_tsv="$1"
  local regions_list_file="$2"
  local seed_total="$3"
  local passed_total="$4"
  local out_file="$5"

  local generated_at pass_ratio norm_min_ratio
  local bl_json_file="${WORK_DIR}/bl.json"
  local skel_json_file="${WORK_DIR}/skel.json"
  local rows_json_file="${WORK_DIR}/rows.json"

  generated_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  pass_ratio="$(awk -v s="$seed_total" -v p="$passed_total" 'BEGIN { if (s <= 0) printf "0.0000"; else printf "%.4f", p / s }')"
  norm_min_ratio="$(awk -v r="$MIN_PASS_RATIO" 'BEGIN { printf "%.4f", r + 0 }')"

  # Read active blacklist rules into a JSON string array
  if [ -f "$BLACKLIST_FILE" ]; then
    awk '
      {
        sub(/#.*/, "")
        gsub(/\r/, "")
        gsub(/^[ \t]+|[ \t]+$/, "")
        if (length($0) > 0) print tolower($0)
      }
    ' "$BLACKLIST_FILE" | jq -R . | jq -s . > "$bl_json_file"
  else
    printf '[]\n' > "$bl_json_file"
  fi

  # Build empty skeleton for every region declared in seed-pools.json
  jq -R . < "$regions_list_file" | jq -s 'reduce .[] as $r ({}; .[$r] = [])' > "$skel_json_file"

  # Convert PASS TSV rows into a JSON array
  awk -F'\t' '$1 == "PASS" { print }' "$results_tsv" | \
  jq -R -s '
    split("\n")
    | map(select(length > 0))
    | map(split("\t"))
    | map({
        region: .[1],
        entry: {
          domain: .[3],
          category: .[2],
          cn_rtt_ms: (.[4] | tonumber),
          http_code: (.[5] | tonumber),
          kex: .[6],
          cdn: .[7],
          cert_days: (.[8] | tonumber)
        }
      })
  ' > "$rows_json_file"

  jq -n \
    --arg generated_at "$generated_at" \
    --arg probe_source "$PROBE_SOURCE" \
    --argjson ttl_hours "$((TTL_HOURS + 0))" \
    --argjson seed_total "$((seed_total + 0))" \
    --argjson passed_total "$((passed_total + 0))" \
    --argjson pass_ratio "$pass_ratio" \
    --argjson min_pass_ratio "$norm_min_ratio" \
    --argjson min_total_pass "$((MIN_TOTAL_PASS + 0))" \
    --argjson probe_timeout "$((PROBE_TIMEOUT + 0))" \
    --slurpfile blacklist "$bl_json_file" \
    --slurpfile skeleton "$skel_json_file" \
    --slurpfile rows "$rows_json_file" \
    '
    {
      schema_version: 1,
      generated_at: $generated_at,
      ttl_hours: $ttl_hours,
      probe_meta: {
        source: $probe_source,
        seed_total: $seed_total,
        passed_total: $passed_total,
        pass_ratio: $pass_ratio,
        min_pass_ratio: $min_pass_ratio,
        min_total_pass: $min_total_pass,
        probe_timeout_sec: $probe_timeout,
        tls_min: "TLSv1.3",
        alpn: "h2",
        min_cert_days: 30
      },
      blacklist: $blacklist[0],
      regions: (
        reduce $rows[0][] as $item ($skeleton[0]; .[$item.region] += [$item.entry])
        | with_entries(.value |= sort_by(.cn_rtt_ms, .domain))
      )
    }
    ' > "$out_file"
}

# ------------------------------------------------------------------------------
# Publish Handlers (none / copy / git)
# ------------------------------------------------------------------------------
publish_output() {
  local src_file="$1"
  case "${PUBLISH_MODE:-none}" in
    none)
      return 0
      ;;
    copy)
      if [ -z "${PUBLISH_DIR:-}" ]; then
        log_err "PUBLISH_MODE=copy requires PUBLISH_DIR to be set."
        return 1
      fi
      mkdir -p "$PUBLISH_DIR"
      TMP_PUB_FILE="$(mktemp "${PUBLISH_DIR}/.sni-pools.pub.XXXXXX")"
      cp "$src_file" "$TMP_PUB_FILE"
      if ! jq empty "$TMP_PUB_FILE" >/dev/null 2>&1; then
        log_err "Publish validation failed for ${TMP_PUB_FILE}"
        rm -f "$TMP_PUB_FILE"
        TMP_PUB_FILE=""
        return 1
      fi
      chmod 644 "$TMP_PUB_FILE"
      mv -f "$TMP_PUB_FILE" "${PUBLISH_DIR}/sni-pools.json"
      TMP_PUB_FILE=""
      log_info "Published atomically to ${PUBLISH_DIR}/sni-pools.json"
      return 0
      ;;
    git)
      if ! command -v git >/dev/null 2>&1; then
        log_err "PUBLISH_MODE=git requires git to be installed."
        return 1
      fi
      local abs_src repo_dir
      abs_src="$(cd "$(dirname "$src_file")" && pwd)/$(basename "$src_file")"
      repo_dir="$(dirname "$abs_src")"
      if ! git -C "$repo_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        log_err "PUBLISH_MODE=git: ${repo_dir} is not inside a git repository."
        return 1
      fi
      git -C "$repo_dir" add -- "$abs_src"
      if git -C "$repo_dir" diff --cached --quiet -- "$abs_src"; then
        log_info "PUBLISH_MODE=git: no changes in ${abs_src}; skipping commit/push."
        return 0
      fi
      git -C "$repo_dir" commit -m "chore(pools): refresh CN direct SNI pools ($(date -u '+%Y-%m-%dT%H:%M:%SZ'))"
      git -C "$repo_dir" push
      log_info "PUBLISH_MODE=git: committed and pushed ${abs_src}."
      return 0
      ;;
    *)
      log_err "Unsupported PUBLISH_MODE: ${PUBLISH_MODE} (expected: none | copy | git)"
      return 1
      ;;
  esac
}

# ------------------------------------------------------------------------------
# Cleanup & CLI Parsing
# ------------------------------------------------------------------------------
cleanup_runtime() {
  if [ -n "${TMP_OUT_FILE:-}" ] && [ -f "$TMP_OUT_FILE" ]; then
    rm -f "$TMP_OUT_FILE"
  fi
  if [ -n "${TMP_PUB_FILE:-}" ] && [ -f "$TMP_PUB_FILE" ]; then
    rm -f "$TMP_PUB_FILE"
  fi
  if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
}

usage() {
  cat <<'EOF'
Usage: check-cn-sni.sh [OPTIONS]

Mainland China direct SNI clean-pool probe & atomic publisher.

Options:
  --dry-run      Run probes and print summary without overwriting OUTPUT_FILE
  -h, --help     Show this help message

Key Environment Variables:
  SEED_FILE, BLACKLIST_FILE, OUTPUT_FILE, MAX_JOBS, PROBE_TIMEOUT, TTL_HOURS,
  MIN_PASS_RATIO, MIN_TOTAL_PASS, PROBE_SOURCE, PUBLISH_MODE (none|copy|git),
  PUBLISH_DIR, DRY_RUN (0|1), SB_SNI_LIB_ONLY (0|1)
EOF
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; return 0 ;;
      *)
        log_err "Unknown argument: $1"
        usage >&2
        return 1
        ;;
    esac
    shift
  done

  clear_proxy_env
  check_dependencies || return 1
  detect_timeout_cmd
  detect_openssl_groups
  check_transparent_proxy_hint

  if [ ! -f "$SEED_FILE" ]; then
    log_err "Seed file not found: ${SEED_FILE}"
    return 1
  fi
  if ! jq empty "$SEED_FILE" >/dev/null 2>&1; then
    log_err "Seed file is not valid JSON: ${SEED_FILE}"
    return 1
  fi

  case "$MAX_JOBS" in ''|*[!0-9]*|0) MAX_JOBS=8 ;; esac
  case "$PROBE_TIMEOUT" in ''|*[!0-9]*|0) PROBE_TIMEOUT=5 ;; esac
  case "$TTL_HOURS" in ''|*[!0-9]*|0) TTL_HOURS=72 ;; esac

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/check-cn-sni.XXXXXX")"
  trap cleanup_runtime EXIT INT TERM

  local regions_file="${WORK_DIR}/regions.txt"
  local seeds_tsv="${WORK_DIR}/seeds.tsv"
  local results_tsv="${WORK_DIR}/results.tsv"
  local fifo_path="${WORK_DIR}/tokens.fifo"

  jq -r '.regions | keys_unsorted[]' "$SEED_FILE" > "$regions_file"

  # Support both object items ({"domain":"...","category":"..."}) and plain string items
  jq -r '
    .regions
    | to_entries[]
    | .key as $reg
    | .value[]
    | if type == "object" then
        [$reg, (.category // "general"), (.domain // "")]
      else
        [$reg, "general", .]
      end
    | @tsv
  ' "$SEED_FILE" > "$seeds_tsv"

  local seed_total
  seed_total="$(wc -l < "$seeds_tsv" | awk '{ print $1 + 0 }')"
  log_info "Starting CN-direct probe: seeds=${seed_total}, max_jobs=${MAX_JOBS}, timeout=${PROBE_TIMEOUT}s, openssl_groups=${OPENSSL_GROUPS:-default}, timeout_style=${TIMEOUT_STYLE}"

  if [ "$seed_total" -le 0 ]; then
    log_err "[CIRCUIT-BREAK] Seed pool is empty (${SEED_FILE}); preserving existing ${OUTPUT_FILE}."
    return 2
  fi

  # FIFO named-pipe token bucket (compatible with Bash 3.2-5.x, no wait -n)
  mkfifo "$fifo_path"
  exec 3<>"$fifo_path"
  rm -f "$fifo_path"

  local i=0
  while [ "$i" -lt "$MAX_JOBS" ]; do
    printf '\n' >&3
    i=$((i + 1))
  done

  local idx=0 region category domain
  while IFS=$'\t' read -r region category domain; do
    [ -n "$region" ] || continue
    read -r -u 3
    idx=$((idx + 1))
    (
      trap 'printf "\n" >&3' EXIT
      probe_domain "$region" "$category" "$domain" > "${WORK_DIR}/res_${idx}.tsv"
    ) &
  done < "$seeds_tsv"

  wait
  exec 3>&-

  : > "$results_tsv"
  local k=1
  while [ "$k" -le "$idx" ]; do
    if [ -f "${WORK_DIR}/res_${k}.tsv" ]; then
      cat "${WORK_DIR}/res_${k}.tsv" >> "$results_tsv"
    fi
    k=$((k + 1))
  done

  local passed_total failed_total
  passed_total="$(awk -F'\t' '$1 == "PASS" { c++ } END { print c + 0 }' "$results_tsv")"
  failed_total=$((seed_total - passed_total))
  log_info "Probe completed: passed=${passed_total}/${seed_total}, failed=${failed_total}"

  # Circuit breaker protection: never overwrite existing OUTPUT_FILE on unhealthy results
  if should_circuit_break "$seed_total" "$passed_total" "$MIN_PASS_RATIO" "$MIN_TOTAL_PASS"; then
    log_err "[CIRCUIT-BREAK] Probe pass health below threshold (passed=${passed_total}/${seed_total}, min_ratio=${MIN_PASS_RATIO}, min_total=${MIN_TOTAL_PASS}). Preserving existing ${OUTPUT_FILE}!"
    return 2
  fi

  # Atomic write via same-directory temp file + jq validation
  local out_dir
  out_dir="$(dirname "$OUTPUT_FILE")"
  mkdir -p "$out_dir"
  TMP_OUT_FILE="$(mktemp "${out_dir}/.sni-pools.tmp.XXXXXX")"

  if ! build_output_json "$results_tsv" "$regions_file" "$seed_total" "$passed_total" "$TMP_OUT_FILE"; then
    log_err "Failed to assemble output JSON; preserving existing ${OUTPUT_FILE}."
    return 1
  fi

  if ! jq empty "$TMP_OUT_FILE" >/dev/null 2>&1; then
    log_err "Generated JSON failed jq validation; preserving existing ${OUTPUT_FILE}."
    return 1
  fi

  if [ "${DRY_RUN:-0}" = "1" ]; then
    log_info "[DRY_RUN=1] Validated JSON successfully; skipping write to ${OUTPUT_FILE}."
    jq '{schema_version, generated_at, ttl_hours, probe_meta, region_counts: (.regions | with_entries(.value |= length))}' "$TMP_OUT_FILE"
    rm -f "$TMP_OUT_FILE"
    TMP_OUT_FILE=""
    return 0
  fi

  chmod 644 "$TMP_OUT_FILE"
  mv -f "$TMP_OUT_FILE" "$OUTPUT_FILE"
  TMP_OUT_FILE=""
  log_info "Atomically updated ${OUTPUT_FILE} (${passed_total}/${seed_total} passed)."

  publish_output "$OUTPUT_FILE" || return 1
  return 0
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ] && [ "${SB_SNI_LIB_ONLY:-0}" != "1" ]; then
  main "$@"
fi
