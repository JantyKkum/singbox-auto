#!/usr/bin/env bash
# Automated pure-Bash unit & integration test suite for singbox-auto.
# Runs safely inside isolated temp directories without touching host /etc/sing-box.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/singbox-auto-tests.XXXXXX")"
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '\033[1;32m[PASS]\033[0m %s\n' "$*"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2
}

skip() {
    SKIP_COUNT=$((SKIP_COUNT + 1))
    printf '\033[1;33m[SKIP]\033[0m %s\n' "$*"
}

section() {
    printf '\n\033[1;36m=== %s ===\033[0m\n' "$*"
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local desc="$3"
    if [ "$actual" = "$expected" ]; then
        pass "$desc"
    else
        fail "$desc (expected='$expected', actual='$actual')"
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local desc="$3"
    case "$haystack" in
        *"$needle"*) pass "$desc" ;;
        *) fail "$desc (missing '$needle' in '$haystack')" ;;
    esac
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local desc="$3"
    case "$haystack" in
        *"$needle"*) fail "$desc (unexpected '$needle' in '$haystack')" ;;
        *) pass "$desc" ;;
    esac
}

assert_rc() {
    local actual_rc="$1"
    local expected_rc="$2"
    local desc="$3"
    if [ "$actual_rc" -eq "$expected_rc" ]; then
        pass "$desc"
    else
        fail "$desc (expected rc=$expected_rc, actual rc=$actual_rc)"
    fi
}

# ---------------------------------------------------------------------------
# Suite 1: Syntax & LF line-ending checks
# ---------------------------------------------------------------------------
test_syntax_and_lf() {
    section "Suite 1: Shell syntax & LF line endings"

    local sh_files=()
    local f
    while IFS= read -r f; do
        [ -n "$f" ] && sh_files+=("$f")
    done < <(find "$REPO_ROOT" -path "$REPO_ROOT/.git" -prune -o -type f -name '*.sh' -print | sort)

    if [ "${#sh_files[@]}" -eq 0 ]; then
        fail "No .sh files found under $REPO_ROOT"
        return
    fi

    local crlf_bad=0
    local syntax_bad=0
    for f in "${sh_files[@]}"; do
        local rel="${f#"$REPO_ROOT"/}"
        if LC_ALL=C grep -q $'\r' "$f"; then
            fail "CRLF detected in $rel"
            crlf_bad=1
        fi
        if ! bash -n "$f" 2>"$TMP_ROOT/bash_n.err"; then
            fail "bash -n failed for $rel: $(cat "$TMP_ROOT/bash_n.err")"
            syntax_bad=1
        fi
    done

    [ "$crlf_bad" -eq 0 ] && pass "All ${#sh_files[@]} shell scripts use LF line endings (no CRLF)"
    [ "$syntax_bad" -eq 0 ] && pass "All ${#sh_files[@]} shell scripts pass bash -n syntax check"

    if command -v shellcheck >/dev/null 2>&1; then
        local sc_bad=0
        for f in "${sh_files[@]}"; do
            local rel="${f#"$REPO_ROOT"/}"
            if ! shellcheck -S error "$f" >/dev/null 2>"$TMP_ROOT/sc.err"; then
                fail "shellcheck (-S error) failed for $rel: $(head -n 5 "$TMP_ROOT/sc.err")"
                sc_bad=1
            fi
        done
        [ "$sc_bad" -eq 0 ] && pass "All shell scripts pass shellcheck (-S error)"
    else
        skip "shellcheck not installed; skipping static lint"
    fi
}

# ---------------------------------------------------------------------------
# Suite 2: JSON Schema & Seed Pool validation
# ---------------------------------------------------------------------------
test_pools_and_schema() {
    section "Suite 2: JSON schema, seed pools & blacklist hygiene"

    if ! command -v jq >/dev/null 2>&1; then
        fail "jq is required for JSON schema & pool tests"
        return
    fi

    local seed_file="$REPO_ROOT/pools/seed-pools.json"
    local pool_file="$REPO_ROOT/pools/sni-pools.json"
    local bl_file="$REPO_ROOT/pools/blacklist.txt"

    for req in "$seed_file" "$pool_file" "$bl_file"; do
        if [ ! -f "$req" ]; then
            fail "Required file missing: ${req#"$REPO_ROOT"/}"
            return
        fi
    done

    if jq empty "$seed_file" 2>/dev/null; then
        pass "pools/seed-pools.json is valid JSON"
    else
        fail "pools/seed-pools.json is invalid JSON"
        return
    fi

    if jq empty "$pool_file" 2>/dev/null; then
        pass "pools/sni-pools.json is valid JSON"
    else
        fail "pools/sni-pools.json is invalid JSON"
        return
    fi

    assert_eq "$(jq -r '.schema_version' "$seed_file")" "1" "seed-pools.json schema_version == 1"
    assert_eq "$(jq -r '.schema_version' "$pool_file")" "1" "sni-pools.json schema_version == 1"

    local pool_meta_ok
    pool_meta_ok=$(jq -r 'has("generated_at") and has("ttl_hours") and has("probe_meta") and has("blacklist") and has("regions")' "$pool_file")
    assert_eq "$pool_meta_ok" "true" "sni-pools.json contains required top-level fields"

    local regions=(jp sg hk uk us my de default)
    local r count pool_type
    local region_err=0
    for r in "${regions[@]}"; do
        count=$(jq -r --arg r "$r" '(.regions[$r] // []) | length' "$seed_file")
        if [ "$count" -lt 1 ]; then
            fail "seed-pools.json region '$r' is missing or empty"
            region_err=1
        fi
        pool_type=$(jq -r --arg r "$r" '(.regions[$r] | type) // "null"' "$pool_file")
        if [ "$pool_type" != "array" ]; then
            fail "sni-pools.json region '$r' is not an array (got $pool_type)"
            region_err=1
        fi
    done
    [ "$region_err" -eq 0 ] && pass "All 8 required regions present and non-empty in seed-pools.json & structured in sni-pools.json"

    # Cross-check: zero seed domains may hit pools/blacklist.txt
    if [ -f "$REPO_ROOT/check-cn-sni.sh" ]; then
        local bl_hits
        bl_hits=$(
            SB_SNI_LIB_ONLY=1 source "$REPO_ROOT/check-cn-sni.sh"
            jq -r '.regions[] | .[] | if type == "object" then .domain else . end' "$seed_file" | sort -u | while IFS= read -r dom; do
                [ -z "$dom" ] && continue
                if is_blacklisted "$dom" "$bl_file"; then
                    printf '%s\n' "$dom"
                fi
            done
        )
        if [ -z "$bl_hits" ]; then
            pass "Zero domains in pools/seed-pools.json match pools/blacklist.txt"
        else
            fail "Seed pool domains hit blacklist: $(printf '%s' "$bl_hits" | tr '\n' ' ')"
        fi
    else
        fail "check-cn-sni.sh missing; cannot verify blacklist against seed pool"
    fi
}

# ---------------------------------------------------------------------------
# Suite 3: deploy-sb-sni.sh pure functions
# ---------------------------------------------------------------------------
test_deploy_pure_functions() {
    section "Suite 3: deploy-sb-sni.sh pure functions"

    local deploy_script="$REPO_ROOT/deploy-sb-sni.sh"
    local bl_file="$REPO_ROOT/pools/blacklist.txt"
    if [ ! -f "$deploy_script" ]; then
        fail "deploy-sb-sni.sh not found"
        return
    fi

    (
        SB_SNI_LIB_ONLY=1
        export SB_SNI_LIB_ONLY
        # shellcheck disable=SC1090
        source "$deploy_script"

        # 3.1 is_valid_domain
        is_valid_domain "ftp.riken.jp" && echo "OK:valid_riken" || echo "BAD:valid_riken"
        is_valid_domain "mirror.nus.edu.sg" && echo "OK:valid_nus" || echo "BAD:valid_nus"
        is_valid_domain "a-b.co.uk" && echo "OK:valid_hyphen" || echo "BAD:valid_hyphen"
        ! is_valid_domain "" && echo "OK:invalid_empty" || echo "BAD:invalid_empty"
        ! is_valid_domain "example.com/path" && echo "OK:invalid_slash" || echo "BAD:invalid_slash"
        ! is_valid_domain "bad domain.com" && echo "OK:invalid_space" || echo "BAD:invalid_space"
        ! is_valid_domain "evil.com;id" && echo "OK:invalid_semi" || echo "BAD:invalid_semi"
        ! is_valid_domain "-leading.example.com" && echo "OK:invalid_lead_hyphen" || echo "BAD:invalid_lead_hyphen"
        ! is_valid_domain "http://ftp.riken.jp" && echo "OK:invalid_scheme" || echo "BAD:invalid_scheme"

        # 3.2 is_blacklisted
        if [ -f "$bl_file" ]; then
            is_blacklisted "addons.mozilla.org" "$bl_file" && echo "OK:bl_exact" || echo "BAD:bl_exact"
            is_blacklisted "sub.apple.com" "$bl_file" && echo "OK:bl_wildcard" || echo "BAD:bl_wildcard"
            is_blacklisted "my-hiddify.example.org" "$bl_file" && echo "OK:bl_keyword" || echo "BAD:bl_keyword"
            is_blacklisted "addons.mozilla.org" && echo "OK:bl_embedded" || echo "BAD:bl_embedded"
            is_blacklisted "edge-foo-01.example.net" "edge-*.example.net" && echo "OK:bl_glob" || echo "BAD:bl_glob"
            ! is_blacklisted "ftp.riken.jp" "$bl_file" && echo "OK:bl_allow_riken" || echo "BAD:bl_allow_riken"
        else
            echo "BAD:bl_file_missing"
        fi

        # 3.3 is_private_ip
        is_private_ip "127.0.0.1" && echo "OK:priv_loopback" || echo "BAD:priv_loopback"
        is_private_ip "10.0.0.1" && echo "OK:priv_10" || echo "BAD:priv_10"
        is_private_ip "172.16.0.1" && echo "OK:priv_172_16" || echo "BAD:priv_172_16"
        is_private_ip "192.168.1.1" && echo "OK:priv_192" || echo "BAD:priv_192"
        is_private_ip "100.64.0.1" && echo "OK:priv_cgnat" || echo "BAD:priv_cgnat"
        ! is_private_ip "8.8.8.8" && echo "OK:pub_8888" || echo "BAD:pub_8888"
        ! is_private_ip "134.160.38.1" && echo "OK:pub_riken" || echo "BAD:pub_riken"
        ! is_private_ip "172.32.0.1" && echo "OK:pub_172_32" || echo "BAD:pub_172_32"

        # 3.4 is_cloudflare_ip
        is_cloudflare_ip "104.16.1.1" && echo "OK:cf_104_16" || echo "BAD:cf_104_16"
        is_cloudflare_ip "172.64.1.1" && echo "OK:cf_172_64" || echo "BAD:cf_172_64"
        ! is_cloudflare_ip "8.8.8.8" && echo "OK:noncf_8888" || echo "BAD:noncf_8888"
        ! is_cloudflare_ip "134.160.38.1" && echo "OK:noncf_riken" || echo "BAD:noncf_riken"

        # 3.5 detect_cdn_from_headers
        printf 'CDN_CF1=%s\n' "$(detect_cdn_from_headers $'HTTP/2 200\r\ncf-ray: 8a1b2c-NRT\r\n')"
        printf 'CDN_CF2=%s\n' "$(detect_cdn_from_headers $'HTTP/2 200\r\nServer: cloudflare\r\n')"
        printf 'CDN_AMZ=%s\n' "$(detect_cdn_from_headers $'HTTP/2 200\r\nx-amz-cf-id: AbCdEf123\r\n')"
        printf 'CDN_FST=%s\n' "$(detect_cdn_from_headers $'HTTP/2 200\r\nx-served-by: cache-nrt-rjtf7700021-NRT\r\n')"
        printf 'CDN_AKA=%s\n' "$(detect_cdn_from_headers $'HTTP/2 200\r\nServer: AkamaiGHost\r\n')"
        printf 'CDN_NONE=%s\n' "$(detect_cdn_from_headers $'HTTP/2 200\r\nServer: nginx\r\nContent-Type: text/html\r\n')"

        # 3.6 cert_days_remaining
        # 2025-01-01 00:00:00 UTC = 1735689600
        printf 'DAYS_NORM=%s\n' "$(cert_days_remaining 'Jul  1 00:00:00 2025 GMT' 1735689600)"
        printf 'DAYS_SINGLE=%s\n' "$(cert_days_remaining 'May  5 12:00:00 2027 GMT' 1735689600)"
        printf 'DAYS_DOUBLE=%s\n' "$(cert_days_remaining 'Dec 31 00:00:00 2025 GMT' 1735689600)"
        # 2028-01-01 00:00:00 UTC = 1830297600 (2028 is leap year -> Jan 31 + Feb 29 = 60 days to Mar 1)
        printf 'DAYS_LEAP=%s\n' "$(cert_days_remaining 'Mar  1 00:00:00 2028 GMT' 1830297600)"
        printf 'DAYS_EXPIRED=%s\n' "$(cert_days_remaining 'Dec  1 00:00:00 2024 GMT' 1735689600)"

        # 3.7 compute_score (fast direct MLKEM vs slow CF non-MLKEM)
        # Signature check will be aligned with deploy-sb-sni.sh once landed.
        printf 'SCORE_BEST=%s\n' "$(compute_score 12 none X25519MLKEM768 200 120)"
        printf 'SCORE_CDN=%s\n' "$(compute_score 12 cloudflare X25519 403 35)"
        printf 'SCORE_SLOW=%s\n' "$(compute_score 450 akamai X25519 404 40)"

        # 3.8 resolve_region_fallback_order
        printf 'FB_TW=%s\n' "$(resolve_region_fallback_order tw | tr '\n' ' ')"
        printf 'FB_NL=%s\n' "$(resolve_region_fallback_order nl | tr '\n' ' ')"
        printf 'FB_CA=%s\n' "$(resolve_region_fallback_order ca | tr '\n' ' ')"
        printf 'FB_UNK=%s\n' "$(resolve_region_fallback_order unknown | tr '\n' ' ')"
    ) > "$TMP_ROOT/pure.out" 2>"$TMP_ROOT/pure.err"

    local sub_rc=$?
    if [ "$sub_rc" -ne 0 ]; then
        fail "Sourcing/running pure functions in deploy-sb-sni.sh failed (rc=$sub_rc): $(cat "$TMP_ROOT/pure.err")"
        return
    fi

    local out
    out="$(cat "$TMP_ROOT/pure.out")"

    local tok
    for tok in \
        valid_riken valid_nus valid_hyphen invalid_empty invalid_slash invalid_space invalid_semi invalid_lead_hyphen invalid_scheme \
        bl_exact bl_wildcard bl_keyword bl_embedded bl_glob bl_allow_riken \
        priv_loopback priv_10 priv_172_16 priv_192 priv_cgnat pub_8888 pub_riken pub_172_32 \
        cf_104_16 cf_172_64 noncf_8888 noncf_riken; do
        if grep -qx "OK:${tok}" "$TMP_ROOT/pure.out"; then
            pass "deploy-sb-sni.sh check: ${tok}"
        else
            fail "deploy-sb-sni.sh check failed: ${tok}"
        fi
    done

    if [ -s "$TMP_ROOT/pure.err" ]; then
        fail "deploy-sb-sni.sh pure functions produced unexpected stderr: $(head -n 3 "$TMP_ROOT/pure.err" | tr '\n' ' ')"
    else
        pass "deploy-sb-sni.sh pure functions emitted zero stderr warnings"
    fi

    local cdn_cf1 cdn_cf2 cdn_amz cdn_fst cdn_aka cdn_none
    cdn_cf1=$(grep '^CDN_CF1=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    cdn_cf2=$(grep '^CDN_CF2=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    cdn_amz=$(grep '^CDN_AMZ=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    cdn_fst=$(grep '^CDN_FST=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    cdn_aka=$(grep '^CDN_AKA=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    cdn_none=$(grep '^CDN_NONE=' "$TMP_ROOT/pure.out" | cut -d= -f2-)

    assert_eq "$cdn_cf1" "cloudflare" "detect_cdn_from_headers recognizes cf-ray"
    assert_eq "$cdn_cf2" "cloudflare" "detect_cdn_from_headers recognizes Server: cloudflare"
    assert_eq "$cdn_amz" "cloudfront" "detect_cdn_from_headers recognizes x-amz-cf-id"
    assert_eq "$cdn_fst" "fastly" "detect_cdn_from_headers recognizes x-served-by (Fastly)"
    assert_eq "$cdn_aka" "akamai" "detect_cdn_from_headers recognizes Akamai"
    assert_eq "$cdn_none" "none" "detect_cdn_from_headers returns none for direct nginx"

    local d_norm d_single d_double d_leap d_exp
    d_norm=$(grep '^DAYS_NORM=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    d_single=$(grep '^DAYS_SINGLE=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    d_double=$(grep '^DAYS_DOUBLE=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    d_leap=$(grep '^DAYS_LEAP=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    d_exp=$(grep '^DAYS_EXPIRED=' "$TMP_ROOT/pure.out" | cut -d= -f2-)

    assert_eq "$d_norm" "181" "cert_days_remaining normal date (2025-01-01 -> 2025-07-01 == 181)"
    assert_eq "$d_single" "854" "cert_days_remaining single-digit space-padded & cross-year (May  5 12:00:00 2027)"
    assert_eq "$d_double" "364" "cert_days_remaining double-digit day (Dec 31 2025)"
    assert_eq "$d_leap" "60" "cert_days_remaining leap year 2028 (Jan 1 -> Mar 1 == 60)"
    if [[ "$d_exp" =~ ^-[0-9]+$ ]] && [ "$d_exp" -lt 0 ]; then
        pass "cert_days_remaining expired cert returns negative ($d_exp)"
    else
        fail "cert_days_remaining expired cert expected negative, got '$d_exp'"
    fi

    local s_best s_cdn s_slow
    s_best=$(grep '^SCORE_BEST=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    s_cdn=$(grep '^SCORE_CDN=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    s_slow=$(grep '^SCORE_SLOW=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    if [[ "$s_best" =~ ^[0-9]+$ ]] && [[ "$s_cdn" =~ ^[0-9]+$ ]] && [[ "$s_slow" =~ ^[0-9]+$ ]] \
       && [ "$s_best" -gt "$s_cdn" ] && [ "$s_best" -gt "$s_slow" ]; then
        pass "compute_score ranks fast direct MLKEM ($s_best) > CF ($s_cdn) and slow CDN ($s_slow)"
    else
        fail "compute_score ranking invalid (best='$s_best', cf='$s_cdn', slow='$s_slow')"
    fi

    local fb_tw fb_nl fb_ca fb_unk
    fb_tw=$(grep '^FB_TW=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    fb_nl=$(grep '^FB_NL=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    fb_ca=$(grep '^FB_CA=' "$TMP_ROOT/pure.out" | cut -d= -f2-)
    fb_unk=$(grep '^FB_UNK=' "$TMP_ROOT/pure.out" | cut -d= -f2-)

    assert_contains "$fb_tw" "hk" "resolve_region_fallback_order(tw) includes hk"
    assert_contains "$fb_tw" "default" "resolve_region_fallback_order(tw) ends with default"
    assert_contains "$fb_nl" "de" "resolve_region_fallback_order(nl) includes de"
    assert_contains "$fb_ca" "us" "resolve_region_fallback_order(ca) includes us"
    assert_contains "$fb_unk" "default" "resolve_region_fallback_order(unknown) falls back to default"
}

# ---------------------------------------------------------------------------
# Suite 4: Upstream patching accuracy & AnyTLS .config_cache fix
# ---------------------------------------------------------------------------
test_upstream_patching() {
    section "Suite 4: Upstream patching & AnyTLS cache fix"

    local deploy_script="$REPO_ROOT/deploy-sb-sni.sh"
    local mock_upstream="$REPO_ROOT/tests/fixtures/mock-upstream.sh"
    if [ ! -f "$deploy_script" ] || [ ! -f "$mock_upstream" ]; then
        fail "deploy-sb-sni.sh or mock-upstream.sh missing"
        return
    fi

    local orig_mock_cnt
    orig_mock_cnt=$(grep -o 'addons\.mozilla\.org' "$mock_upstream" | wc -l | tr -d ' ')
    assert_eq "$orig_mock_cnt" "7" "mock-upstream.sh contains exactly 7 addons.mozilla.org anchors"

    local target_sni="ftp.riken.jp"
    local patched_mock="$TMP_ROOT/patched-mock-upstream.sh"

    (
        SB_SNI_LIB_ONLY=1 source "$deploy_script"
        patch_yyds_script "$mock_upstream" "$patched_mock" "$target_sni"
    )
    assert_rc $? 0 "patch_yyds_script succeeds on mock-upstream.sh"

    local rem_cnt new_cnt
    rem_cnt=$(grep -o 'addons\.mozilla\.org' "$patched_mock" | wc -l | tr -d ' ')
    new_cnt=$(grep -o 'ftp\.riken\.jp' "$patched_mock" | wc -l | tr -d ' ')
    assert_eq "$rem_cnt" "0" "patched mock-upstream.sh has 0 remaining addons.mozilla.org"
    assert_eq "$new_cnt" "7" "patched mock-upstream.sh has 7 occurrences of target SNI"
    bash -n "$patched_mock" 2>/dev/null
    assert_rc $? 0 "patched mock-upstream.sh passes bash -n"

    # Real upstream install-singbox-yyds.sh check (if local copy exists or provided via REAL_YYDS_SCRIPT)
    local real_yyds="${REAL_YYDS_SCRIPT:-}"
    if [ -z "$real_yyds" ] && [ -f "/mnt/c/Users/25330/.gemini/antigravity/brain/1d134d4e-217d-4bed-8830-e5b6432f32b7/scratch/install-singbox-yyds.sh" ]; then
        real_yyds="/mnt/c/Users/25330/.gemini/antigravity/brain/1d134d4e-217d-4bed-8830-e5b6432f32b7/scratch/install-singbox-yyds.sh"
    fi
    if [ -n "$real_yyds" ] && [ -f "$real_yyds" ]; then
        local real_orig_cnt real_patched="$TMP_ROOT/patched-real-yyds.sh"
        real_orig_cnt=$(grep -o 'addons\.mozilla\.org' "$real_yyds" | wc -l | tr -d ' ')
        assert_eq "$real_orig_cnt" "7" "real install-singbox-yyds.sh contains 7 addons.mozilla.org anchors"
        (
            SB_SNI_LIB_ONLY=1 source "$deploy_script"
            patch_yyds_script "$real_yyds" "$real_patched" "$target_sni"
        )
        assert_rc $? 0 "patch_yyds_script succeeds on real install-singbox-yyds.sh"
        assert_eq "$(grep -o 'addons\.mozilla\.org' "$real_patched" | wc -l | tr -d ' ')" "0" "patched real install-singbox-yyds.sh has 0 addons.mozilla.org"
        assert_eq "$(grep -o 'ftp\.riken\.jp' "$real_patched" | wc -l | tr -d ' ')" "7" "patched real install-singbox-yyds.sh has 7 target SNI replacements"
        bash -n "$real_patched" 2>/dev/null
        assert_rc $? 0 "patched real install-singbox-yyds.sh passes bash -n"
    else
        skip "Real install-singbox-yyds.sh not mounted (set REAL_YYDS_SCRIPT to verify against full upstream)"
    fi

    # patch_fscarmen_script test
    local fake_fscarmen="$TMP_ROOT/fscarmen-in.sh"
    local patched_fscarmen="$TMP_ROOT/fscarmen-out.sh"
    cat > "$fake_fscarmen" <<'EOF'
#!/usr/bin/env bash
TLS_SERVER_DEFAULT=addons.mozilla.org
echo "Using $TLS_SERVER_DEFAULT"
EOF
    (
        SB_SNI_LIB_ONLY=1 source "$deploy_script"
        patch_fscarmen_script "$fake_fscarmen" "$patched_fscarmen" "$target_sni"
    )
    assert_rc $? 0 "patch_fscarmen_script succeeds"
    assert_contains "$(cat "$patched_fscarmen")" "TLS_SERVER_DEFAULT=${target_sni}" "patch_fscarmen_script replaces TLS_SERVER_DEFAULT"
    assert_not_contains "$(cat "$patched_fscarmen")" "addons.mozilla.org" "patch_fscarmen_script removes addons.mozilla.org"
    bash -n "$patched_fscarmen" 2>/dev/null
    assert_rc $? 0 "patched fscarmen script passes bash -n"

    # fix_yyds_anytls_cache test (using patched mock-upstream.sh with HY2 + AnyTLS only)
    local mock_dir="$TMP_ROOT/mock-anytls-run"
    mkdir -p "$mock_dir"
    MOCK_ROOT="$mock_dir" \
    MOCK_PROTOCOLS="2 5" \
    MOCK_CUSTOM_IP="" \
    bash "$patched_mock" <<< "" >/dev/null
    assert_rc $? 0 "patched mock-upstream.sh runs cleanly for HY2 + AnyTLS (no VLESS Reality)"

    if grep -q '^REALITY_SNI=' "$mock_dir/.config_cache"; then
        fail "mock-upstream.sh failed to reproduce upstream missing REALITY_SNI bug"
    else
        pass "mock-upstream.sh reproduces upstream bug (AnyTLS-only missing REALITY_SNI in .config_cache)"
    fi

    (
        export SINGBOX_CONFIG="$mock_dir/config.json"
        export SINGBOX_CACHE="$mock_dir/.config_cache"
        export SINGBOX_PROTOCOLS="$mock_dir/.protocols"
        SB_SNI_LIB_ONLY=1 source "$deploy_script"
        fix_yyds_anytls_cache
    )
    assert_rc $? 0 "fix_yyds_anytls_cache runs cleanly"
    assert_contains "$(cat "$mock_dir/.config_cache")" "REALITY_SNI=${target_sni}" "fix_yyds_anytls_cache backfills REALITY_SNI from config.json"

    # Idempotency check
    (
        export SINGBOX_CONFIG="$mock_dir/config.json"
        export SINGBOX_CACHE="$mock_dir/.config_cache"
        export SINGBOX_PROTOCOLS="$mock_dir/.protocols"
        SB_SNI_LIB_ONLY=1 source "$deploy_script"
        fix_yyds_anytls_cache
    )
    local sni_lines
    sni_lines=$(grep -c '^REALITY_SNI=' "$mock_dir/.config_cache" || true)
    assert_eq "$sni_lines" "1" "fix_yyds_anytls_cache is idempotent (exactly 1 REALITY_SNI line)"
}

# ---------------------------------------------------------------------------
# Suite 5: check-cn-sni.sh circuit breaker & rollback protection
# ---------------------------------------------------------------------------
test_check_cn_sni() {
    section "Suite 5: check-cn-sni.sh circuit breaker & fallback safety"

    local cn_script="$REPO_ROOT/check-cn-sni.sh"
    if [ ! -f "$cn_script" ]; then
        fail "check-cn-sni.sh not found"
        return
    fi

    (
        SB_SNI_LIB_ONLY=1 source "$cn_script"
        should_circuit_break 100 5 0.20 10 && echo "OK:cb_low_both" || echo "BAD:cb_low_both"
        should_circuit_break 100 15 0.20 10 && echo "OK:cb_low_ratio" || echo "BAD:cb_low_ratio"
        should_circuit_break 20 8 0.20 10 && echo "OK:cb_low_total" || echo "BAD:cb_low_total"
        should_circuit_break 0 0 0.20 10 && echo "OK:cb_zero_seed" || echo "BAD:cb_zero_seed"
        ! should_circuit_break 100 25 0.20 10 && echo "OK:cb_pass_normal" || echo "BAD:cb_pass_normal"
        ! should_circuit_break 50 10 0.20 10 && echo "OK:cb_pass_boundary" || echo "BAD:cb_pass_boundary"
    ) > "$TMP_ROOT/cb.out" 2>"$TMP_ROOT/cb.err"

    local tok
    for tok in cb_low_both cb_low_ratio cb_low_total cb_zero_seed cb_pass_normal cb_pass_boundary; do
        if grep -qx "OK:${tok}" "$TMP_ROOT/cb.out"; then
            pass "should_circuit_break boundary: ${tok}"
        else
            fail "should_circuit_break boundary failed: ${tok}"
        fi
    done

    # End-to-end unreachable seed pool -> circuit breaker must preserve existing sni-pools.json
    local cb_dir="$TMP_ROOT/cn-cb-run"
    mkdir -p "$cb_dir"
    cat > "$cb_dir/bad-seeds.json" <<'EOF'
{
  "schema_version": 1,
  "description": "Unreachable fake seeds for circuit breaker test",
  "regions": {
    "jp": [
      {"domain": "unreachable-a.invalid", "category": "mirror"},
      {"domain": "unreachable-b.invalid", "category": "edu"}
    ],
    "default": [
      {"domain": "unreachable-c.invalid", "category": "enterprise"}
    ]
  }
}
EOF
    cat > "$cb_dir/sni-pools.json" <<'EOF'
{"schema_version":1,"sentinel":"keep-me-intact","regions":{"jp":["ftp.riken.jp"]}}
EOF
    local before_hash after_hash
    before_hash=$(cat "$cb_dir/sni-pools.json")

    SEED_FILE="$cb_dir/bad-seeds.json" \
    BLACKLIST_FILE="$REPO_ROOT/pools/blacklist.txt" \
    OUTPUT_FILE="$cb_dir/sni-pools.json" \
    MAX_JOBS=2 \
    PROBE_TIMEOUT=1 \
    MIN_PASS_RATIO=0.20 \
    MIN_TOTAL_PASS=2 \
    PUBLISH_MODE=none \
    bash "$cn_script" >"$TMP_ROOT/cn_run.out" 2>"$TMP_ROOT/cn_run.err"
    local run_rc=$?

    if [ "$run_rc" -ne 0 ]; then
        pass "check-cn-sni.sh returns non-zero ($run_rc) when all seeds fail (circuit break)"
    else
        fail "check-cn-sni.sh returned 0 despite 0 passing seeds"
    fi

    after_hash=$(cat "$cb_dir/sni-pools.json")
    assert_eq "$after_hash" "$before_hash" "check-cn-sni.sh preserves existing sni-pools.json on circuit break"
}

# ---------------------------------------------------------------------------
# Suite 6: hooks/hy2-acme.sh config & sb patching
# ---------------------------------------------------------------------------
test_hy2_acme() {
    section "Suite 6: hooks/hy2-acme.sh ACME config & sb URI patching"

    local hy2_script="$REPO_ROOT/hooks/hy2-acme.sh"
    local mock_upstream="$REPO_ROOT/tests/fixtures/mock-upstream.sh"
    if [ ! -f "$hy2_script" ]; then
        fail "hooks/hy2-acme.sh not found"
        return
    fi

    if ! command -v jq >/dev/null 2>&1; then
        fail "jq is required for hooks/hy2-acme.sh tests"
        return
    fi

    # 6.1 detect_singbox_acme_support using mock sing-box binaries in PATH
    local fake_bin="$TMP_ROOT/fake-bin"
    mkdir -p "$fake_bin"

    cat > "$fake_bin/sing-box" <<'EOF'
#!/bin/sh
echo "sing-box version 1.12.4"
echo "Tags: with_gvisor,with_quic,with_acme,with_utls"
EOF
    chmod +x "$fake_bin/sing-box"
    local acme_112
    acme_112=$(PATH="$fake_bin:$PATH" SB_SNI_LIB_ONLY=1 bash -c 'source "$1"; detect_singbox_acme_support' _ "$hy2_script")
    assert_rc $? 0 "detect_singbox_acme_support succeeds for 1.12 with_acme (out=$acme_112)"

    cat > "$fake_bin/sing-box" <<'EOF'
#!/bin/sh
echo "sing-box version 1.14.0"
echo "Tags: with_quic,with_acme"
EOF
    chmod +x "$fake_bin/sing-box"
    local acme_114
    acme_114=$(PATH="$fake_bin:$PATH" SB_SNI_LIB_ONLY=1 bash -c 'source "$1"; detect_singbox_acme_support' _ "$hy2_script")
    assert_rc $? 0 "detect_singbox_acme_support succeeds for 1.14 with_acme (out=$acme_114)"

    cat > "$fake_bin/sing-box" <<'EOF'
#!/bin/sh
echo "sing-box version 1.12.4"
echo "Tags: with_gvisor,with_quic,with_utls"
EOF
    chmod +x "$fake_bin/sing-box"
    PATH="$fake_bin:$PATH" SB_SNI_LIB_ONLY=1 bash -c 'source "$1"; detect_singbox_acme_support >/dev/null 2>&1' _ "$hy2_script"
    local no_acme_rc=$?
    if [ "$no_acme_rc" -ne 0 ]; then
        pass "detect_singbox_acme_support rejects build without with_acme (rc=$no_acme_rc)"
    else
        fail "detect_singbox_acme_support unexpectedly accepted build without with_acme"
    fi

    # Generate realistic config.json, .protocols, .config_cache, and sb via mock-upstream.sh
    local hy2_dir="$TMP_ROOT/hy2-run"
    mkdir -p "$hy2_dir"
    MOCK_ROOT="$hy2_dir" MOCK_PROTOCOLS="2 5" MOCK_CUSTOM_IP="" bash "$mock_upstream" <<< "" >/dev/null

    # 6.2 patch_hy2_config_acme_files
    local cfg_files="$hy2_dir/config-files.json"
    cp "$hy2_dir/config.json" "$cfg_files"
    (
        SB_SNI_LIB_ONLY=1 source "$hy2_script"
        patch_hy2_config_acme_files "$cfg_files" "hy2.example.com" "$hy2_dir/certs/fullchain.pem" "$hy2_dir/certs/privkey.pem" "https://www.wikipedia.org"
    )
    assert_rc $? 0 "patch_hy2_config_acme_files succeeds"
    jq empty "$cfg_files" 2>/dev/null
    assert_rc $? 0 "patch_hy2_config_acme_files produces valid JSON"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .tls.server_name' "$cfg_files")" "hy2.example.com" "acme_files sets hy2-in tls.server_name"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .masquerade' "$cfg_files")" "https://www.wikipedia.org" "acme_files sets hy2-in masquerade"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .type' "$cfg_files")" "anytls" "acme_files leaves anytls-in intact"

    # 6.3 patch_hy2_config_native_acme
    local cfg_native="$hy2_dir/config-native.json"
    cp "$hy2_dir/config.json" "$cfg_native"
    (
        SB_SNI_LIB_ONLY=1 source "$hy2_script"
        patch_hy2_config_native_acme "$cfg_native" "hy2.example.com" "acme@example.com" "cf-test-token-123" "https://www.wikipedia.org"
    )
    assert_rc $? 0 "patch_hy2_config_native_acme succeeds"
    jq empty "$cfg_native" 2>/dev/null
    assert_rc $? 0 "patch_hy2_config_native_acme produces valid JSON"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .tls.server_name' "$cfg_native")" "hy2.example.com" "native_acme sets hy2-in tls.server_name"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .tls.certificate_path // "removed"' "$cfg_native")" "removed" "native_acme removes certificate_path"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .tls.acme.domain[0]' "$cfg_native")" "hy2.example.com" "native_acme sets acme.domain"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .tls.acme.dns01_challenge.provider' "$cfg_native")" "cloudflare" "native_acme sets cloudflare DNS-01 provider"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .tls.acme.dns01_challenge.api_token' "$cfg_native")" "cf-test-token-123" "native_acme sets cloudflare api_token"
    assert_eq "$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .masquerade' "$cfg_native")" "https://www.wikipedia.org" "native_acme sets masquerade"

    # 6.4 patch_sb_hy2_uri (idempotency + runtime URI output check)
    local sb_orig="$hy2_dir/sb"
    local sb_patched1="$hy2_dir/sb.patched1"
    local sb_patched2="$hy2_dir/sb.patched2"
    (
        SB_SNI_LIB_ONLY=1 source "$hy2_script"
        patch_sb_hy2_uri "$sb_orig" "$sb_patched1"
        patch_sb_hy2_uri "$sb_patched1" "$sb_patched2"
    )
    assert_rc $? 0 "patch_sb_hy2_uri succeeds twice (idempotent call)"
    chmod +x "$sb_patched1" "$sb_patched2"
    bash -n "$sb_patched1" 2>/dev/null
    assert_rc $? 0 "patched sb passes bash -n"
    diff -u "$sb_patched1" "$sb_patched2" >/dev/null 2>&1
    assert_rc $? 0 "patch_sb_hy2_uri is strictly idempotent"

    # Runtime behavior A: default cache (no HY2_SNI / HY2_INSECURE) -> preserves legacy output
    local uri_default
    uri_default=$(SINGBOX_CONFIG="$hy2_dir/config.json" \
        SINGBOX_PROTOCOLS="$hy2_dir/.protocols" \
        SINGBOX_CACHE="$hy2_dir/.config_cache" \
        SINGBOX_URI_FILE="$hy2_dir/uris-default.txt" \
        bash "$sb_patched1" uri)
    assert_contains "$uri_default" "sni=www.bing.com&alpn=h3&insecure=1" "patched sb keeps backwards-compatible HY2 URI when real cert is not enabled"

    # Runtime behavior B: real cert enabled via update_cache_kv -> real domain SNI, NO insecure=1
    local cache_real="$hy2_dir/.config_cache.real"
    cp "$hy2_dir/.config_cache" "$cache_real"
    (
        SB_SNI_LIB_ONLY=1 source "$hy2_script"
        update_cache_kv "$cache_real" "HY2_SNI" "hy2.example.com"
        update_cache_kv "$cache_real" "HY2_INSECURE" "0"
        update_cache_kv "$cache_real" "HY2_CONNECT_HOST" "hy2.example.com"
    )
    local uri_real hy2_line
    uri_real=$(SINGBOX_CONFIG="$hy2_dir/config.json" \
        SINGBOX_PROTOCOLS="$hy2_dir/.protocols" \
        SINGBOX_CACHE="$cache_real" \
        SINGBOX_URI_FILE="$hy2_dir/uris-real.txt" \
        bash "$sb_patched1" uri)
    hy2_line=$(printf '%s\n' "$uri_real" | grep '^hy2://' | head -n1)
    assert_contains "$hy2_line" "sni=hy2.example.com" "patched sb outputs real HY2_SNI when HY2_INSECURE=0"
    assert_contains "$hy2_line" "alpn=h3" "patched sb keeps alpn=h3"
    assert_not_contains "$hy2_line" "insecure=1" "patched sb omits insecure=1 when HY2_INSECURE=0"
    assert_not_contains "$hy2_line" "www.bing.com" "patched sb does not emit www.bing.com when HY2_SNI is set"
}

# ---------------------------------------------------------------------------
# Suite 7: scripts/sync-embedded-pool.sh --check
# ---------------------------------------------------------------------------
test_sync_embedded_pool() {
    section "Suite 7: Embedded fallback pool sync check"

    local sync_script="$REPO_ROOT/scripts/sync-embedded-pool.sh"
    if [ ! -f "$sync_script" ]; then
        fail "scripts/sync-embedded-pool.sh not found"
        return
    fi

    bash "$sync_script" --check >"$TMP_ROOT/sync.out" 2>"$TMP_ROOT/sync.err"
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        pass "scripts/sync-embedded-pool.sh --check passes (embedded pool matches seed pool)"
    else
        fail "scripts/sync-embedded-pool.sh --check failed (rc=$rc): $(cat "$TMP_ROOT/sync.out" "$TMP_ROOT/sync.err")"
    fi
}

main() {
    test_syntax_and_lf
    test_pools_and_schema
    test_deploy_pure_functions
    test_upstream_patching
    test_check_cn_sni
    test_hy2_acme
    test_sync_embedded_pool

    printf '\n==========================================\n'
    printf 'Test Summary: PASS=%d  FAIL=%d  SKIP=%d\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
    printf '==========================================\n'

    [ "$FAIL_COUNT" -eq 0 ]
}

main "$@"
