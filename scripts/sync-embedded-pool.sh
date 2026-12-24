#!/usr/bin/env bash
# ==============================================================================
# scripts/sync-embedded-pool.sh
# ==============================================================================
# Builds a compact v1 fallback SNI pool JSON from:
#   - pools/seed-pools.json (first N stable seeds per region, default N=9)
#   - pools/blacklist.txt
# and precisely updates the block between:
#   # === EMBEDDED_POOL_BEGIN ===
#   # === EMBEDDED_POOL_END ===
# in deploy-sb-sni.sh (wrapped in cat <<'__EMBEDDED_SNI_POOL_JSON__').
#
# Usage:
#   bash scripts/sync-embedded-pool.sh            # Update deploy-sb-sni.sh in place
#   bash scripts/sync-embedded-pool.sh --check    # Verify sync status (exit 0=ok, 1=drift)
#   bash scripts/sync-embedded-pool.sh --print    # Print compact embedded JSON to stdout
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SEED_FILE="${SEED_FILE:-${REPO_ROOT}/pools/seed-pools.json}"
BLACKLIST_FILE="${BLACKLIST_FILE:-${REPO_ROOT}/pools/blacklist.txt}"
TARGET_FILE="${TARGET_FILE:-${REPO_ROOT}/deploy-sb-sni.sh}"
PER_REGION_LIMIT="${PER_REGION_LIMIT:-9}"
EMBEDDED_GENERATED_AT="${EMBEDDED_GENERATED_AT:-2026-12-24T00:00:00Z}"
EMBEDDED_TTL_HOURS="${EMBEDDED_TTL_HOURS:-72}"

BEGIN_MARKER="# === EMBEDDED_POOL_BEGIN ==="
END_MARKER="# === EMBEDDED_POOL_END ==="

MODE="sync"
TMP_DIR=""

cleanup() {
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

usage() {
  cat <<'EOF'
Usage: scripts/sync-embedded-pool.sh [OPTIONS]

Options:
  --check            Check whether deploy-sb-sni.sh is in sync (exit 0=sync, 1=drift)
  --print            Print generated compact v1 embedded pool JSON to stdout
  --target <file>    Target script file (default: <repo>/deploy-sb-sni.sh)
  --seed <file>      Seed pools JSON (default: <repo>/pools/seed-pools.json)
  --blacklist <file> Blacklist file (default: <repo>/pools/blacklist.txt)
  --limit <n>        Max seeds per region (default: 9)
  -h, --help         Show this help message
EOF
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --check) MODE="check" ;;
      --print) MODE="print" ;;
      --target)
        shift
        TARGET_FILE="${1:-}"
        ;;
      --seed)
        shift
        SEED_FILE="${1:-}"
        ;;
      --blacklist)
        shift
        BLACKLIST_FILE="${1:-}"
        ;;
      --limit)
        shift
        PER_REGION_LIMIT="${1:-}"
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        printf '[ERROR] Unknown argument: %s\n' "$1" >&2
        usage >&2
        exit 1
        ;;
    esac
    shift
  done
}

check_deps() {
  local cmd
  for cmd in jq awk cmp mktemp; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      printf '[ERROR] Missing required command: %s\n' "$cmd" >&2
      exit 1
    fi
  done
}

# Generate deterministic, readable compact v1 JSON (1 line per region)
generate_embedded_json() {
  local out_json="$1"
  local raw_json

  if [ ! -f "$SEED_FILE" ]; then
    printf '[ERROR] Seed file not found: %s\n' "$SEED_FILE" >&2
    return 1
  fi
  if ! jq empty "$SEED_FILE" >/dev/null 2>&1; then
    printf '[ERROR] Invalid JSON in seed file: %s\n' "$SEED_FILE" >&2
    return 1
  fi

  case "$PER_REGION_LIMIT" in
    ''|*[!0-9]*|0)
      printf '[ERROR] Invalid PER_REGION_LIMIT: %s\n' "$PER_REGION_LIMIT" >&2
      return 1
      ;;
  esac

  local bl_json_file="${TMP_DIR}/blacklist.json"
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

  raw_json="${TMP_DIR}/embedded_raw.json"
  jq -n \
    --slurpfile seed "$SEED_FILE" \
    --arg generated_at "$EMBEDDED_GENERATED_AT" \
    --argjson ttl_hours "$((EMBEDDED_TTL_HOURS + 0))" \
    --argjson limit "$((PER_REGION_LIMIT + 0))" \
    --slurpfile blacklist "$bl_json_file" \
    '
    ($seed[0].regions // {}) as $src_regions
    | {
        schema_version: 1,
        generated_at: $generated_at,
        ttl_hours: $ttl_hours,
        probe_meta: {
          source: "embedded-seed",
          per_region_limit: $limit
        },
        blacklist: $blacklist[0],
        regions: (
          $src_regions
          | with_entries(
              .value |= (
                .[0:$limit]
                | map(
                    if type == "object" then
                      {domain: .domain, category: (.category // "general")}
                    else
                      {domain: ., category: "general"}
                    end
                  )
              )
            )
        )
      }
    ' > "$raw_json"

  # Emit clean multi-line compact JSON (top-level keys + 1 compact line per region)
  {
    printf '{\n'
    printf '  "schema_version": %s,\n' "$(jq -c '.schema_version' "$raw_json")"
    printf '  "generated_at": %s,\n' "$(jq -c '.generated_at' "$raw_json")"
    printf '  "ttl_hours": %s,\n' "$(jq -c '.ttl_hours' "$raw_json")"
    printf '  "probe_meta": %s,\n' "$(jq -c '.probe_meta' "$raw_json")"
    printf '  "blacklist": %s,\n' "$(jq -c '.blacklist' "$raw_json")"
    printf '  "regions": {\n'

    local total_regions idx=0 reg reg_val comma
    total_regions="$(jq -r '.regions | keys_unsorted | length' "$raw_json")"
    while IFS= read -r reg; do
      [ -n "$reg" ] || continue
      idx=$((idx + 1))
      reg_val="$(jq -c --arg r "$reg" '.regions[$r]' "$raw_json")"
      if [ "$idx" -lt "$total_regions" ]; then
        comma=","
      else
        comma=""
      fi
      printf '    "%s": %s%s\n' "$reg" "$reg_val" "$comma"
    done <<EOF
$(jq -r '.regions | keys_unsorted[]' "$raw_json")
EOF

    printf '  }\n'
    printf '}\n'
  } > "$out_json"

  if ! jq empty "$out_json" >/dev/null 2>&1; then
    printf '[ERROR] Generated embedded JSON failed jq validation.\n' >&2
    return 1
  fi
}

render_target_with_embedded() {
  local src_target="$1"
  local json_file="$2"
  local out_target="$3"

  if [ ! -f "$src_target" ]; then
    printf '[ERROR] Target script not found: %s\n' "$src_target" >&2
    return 1
  fi

  # Verify markers appear exactly once in valid order
  local marker_check
  marker_check="$(awk -v bm="$BEGIN_MARKER" -v em="$END_MARKER" '
    {
      line = $0
      gsub(/\r/, "", line)
      trimmed = line
      gsub(/^[ \t]+|[ \t]+$/, "", trimmed)
      if (trimmed == bm) { bc++; bpos = NR }
      if (trimmed == em) { ec++; epos = NR }
    }
    END {
      if (bc != 1 || ec != 1 || bpos >= epos) {
        printf "BAD:%d:%d:%d:%d\n", bc + 0, ec + 0, bpos + 0, epos + 0
      } else {
        printf "OK:%d:%d\n", bpos, epos
      }
    }
  ' "$src_target")"

  case "$marker_check" in
    OK:*) ;;
    *)
      printf '[ERROR] Invalid or missing markers in %s (%s). Expected exact pair:\n  %s\n  %s\n' \
        "$src_target" "$marker_check" "$BEGIN_MARKER" "$END_MARKER" >&2
      return 1
      ;;
  esac

  awk -v bm="$BEGIN_MARKER" -v em="$END_MARKER" -v jf="$json_file" -v sq="'" '
    BEGIN { in_block = 0 }
    {
      line = $0
      sub(/\r$/, "", line)
      trimmed = line
      gsub(/^[ \t]+|[ \t]+$/, "", trimmed)

      if (trimmed == bm) {
        # Preserve original BEGIN marker line and its indentation
        print line
        indent = line
        sub(/[^ \t].*$/, "", indent)
        print indent "cat <<" sq "__EMBEDDED_SNI_POOL_JSON__" sq
        while ((getline jline < jf) > 0) {
          print jline
        }
        close(jf)
        print "__EMBEDDED_SNI_POOL_JSON__"
        in_block = 1
        next
      }

      if (trimmed == em) {
        in_block = 0
        print line
        next
      }

      if (!in_block) {
        print line
      }
    }
  ' "$src_target" > "$out_target"
}

main() {
  parse_args "$@"
  check_deps

  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sync-embedded-pool.XXXXXX")"
  trap cleanup EXIT INT TERM

  local json_file="${TMP_DIR}/embedded-pool.json"
  generate_embedded_json "$json_file"

  if [ "$MODE" = "print" ]; then
    cat "$json_file"
    return 0
  fi

  local rendered_file="${TMP_DIR}/target.rendered.sh"
  render_target_with_embedded "$TARGET_FILE" "$json_file" "$rendered_file"

  if [ "$MODE" = "check" ]; then
    if cmp -s "$TARGET_FILE" "$rendered_file"; then
      printf '[OK] Embedded SNI pool in %s is in sync with %s and %s.\n' \
        "$TARGET_FILE" "$SEED_FILE" "$BLACKLIST_FILE"
      return 0
    else
      printf '[OUT-OF-SYNC] Embedded SNI pool in %s differs from %s + %s.\n' \
        "$TARGET_FILE" "$SEED_FILE" "$BLACKLIST_FILE" >&2
      printf 'Run: bash scripts/sync-embedded-pool.sh\n' >&2
      if command -v diff >/dev/null 2>&1; then
        diff -u "$TARGET_FILE" "$rendered_file" | head -n 40 >&2 || true
      fi
      return 1
    fi
  fi

  # Sync mode: validate syntax before atomic replacement
  if command -v bash >/dev/null 2>&1; then
    if ! bash -n "$rendered_file"; then
      printf '[ERROR] Rendered script failed bash -n syntax check; aborting update.\n' >&2
      return 1
    fi
  fi

  local target_dir tmp_replace
  target_dir="$(dirname "$TARGET_FILE")"
  tmp_replace="$(mktemp "${target_dir}/.deploy-sb-sni.sync.XXXXXX")"
  cp "$rendered_file" "$tmp_replace"
  if [ -x "$TARGET_FILE" ]; then
    chmod 755 "$tmp_replace"
  else
    chmod 644 "$tmp_replace"
  fi
  mv -f "$tmp_replace" "$TARGET_FILE"

  local bytes
  bytes="$(wc -c < "$json_file" | awk '{ print $1 + 0 }')"
  printf '[OK] Synced embedded SNI pool into %s (%s bytes, limit=%s/region).\n' \
    "$TARGET_FILE" "$bytes" "$PER_REGION_LIMIT"
}

main "$@"
