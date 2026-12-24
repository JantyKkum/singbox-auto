#!/usr/bin/env bash
# Docker cross-distro & low-resource LXC (64MB RAM / 64 PIDs) test runner.
# Runs test-unit.sh and DRY_RUN=1 end-to-end checks on Alpine 3.20 & Debian 12.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DOCKER_TEST_MODE="${DOCKER_TEST_MODE:-all}"   # all | unit | bootstrap
SKIP_NET_TESTS="${SKIP_NET_TESTS:-0}"
REQUIRE_DOCKER="${REQUIRE_DOCKER:-0}"
REAL_YYDS_SCRIPT="${REAL_YYDS_SCRIPT:-}"
ALPINE_BASE_IMAGE="${ALPINE_BASE_IMAGE:-alpine:3.20}"
DEBIAN_BASE_IMAGE="${DEBIAN_BASE_IMAGE:-debian:12-slim}"
DOCKER_BUILD_NETWORK="${DOCKER_BUILD_NETWORK:-}"
DOCKER_RUN_NETWORK="${DOCKER_RUN_NETWORK:-}"
DOCKER_HTTP_PROXY="${DOCKER_HTTP_PROXY:-}"
GH_PROXY="${GH_PROXY:-}"

info() { printf '\033[1;34m[DOCKER-TEST]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[DOCKER-SKIP]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[DOCKER-FAIL]\033[0m %s\n' "$*" >&2; }

if ! command -v docker >/dev/null 2>&1; then
    warn "Docker CLI is not installed on this host; skipping containerized tests."
    printf 'To run Docker tests on a Docker-enabled Linux/WSL host:\n'
    printf '  bash %s\n' "$0"
    [ "$REQUIRE_DOCKER" = "1" ] && exit 1 || exit 0
fi

if ! docker info >/dev/null 2>&1; then
    warn "Docker daemon is not reachable (not running or permission denied); skipping containerized tests."
    printf 'Start Docker Desktop / dockerd, then run:\n'
    printf '  bash %s\n' "$0"
    [ "$REQUIRE_DOCKER" = "1" ] && exit 1 || exit 0
fi

MEM_FLAGS=(--memory=64m --pids-limit=64)
BUILD_EXTRA=()
RUN_NET_EXTRA=()
if [ -n "$DOCKER_BUILD_NETWORK" ]; then
    BUILD_EXTRA+=(--network "$DOCKER_BUILD_NETWORK")
fi
if [ -n "$DOCKER_HTTP_PROXY" ]; then
    BUILD_EXTRA+=(--build-arg "http_proxy=${DOCKER_HTTP_PROXY}" --build-arg "https_proxy=${DOCKER_HTTP_PROXY}")
fi
if [ -n "$DOCKER_RUN_NETWORK" ]; then
    RUN_NET_EXTRA+=(--network "$DOCKER_RUN_NETWORK")
fi

EXTRA_MOUNTS=()
EXTRA_ENV=()
if [ -n "$REAL_YYDS_SCRIPT" ] && [ -f "$REAL_YYDS_SCRIPT" ]; then
    EXTRA_MOUNTS+=(-v "${REAL_YYDS_SCRIPT}:/tmp/real-yyds.sh:ro")
    EXTRA_ENV+=(-e "REAL_YYDS_SCRIPT=/tmp/real-yyds.sh")
fi

DRY_NET_ENV=()
if [ -n "$DOCKER_HTTP_PROXY" ]; then
    DRY_NET_ENV+=(-e "http_proxy=${DOCKER_HTTP_PROXY}" -e "https_proxy=${DOCKER_HTTP_PROXY}")
fi
if [ -n "$GH_PROXY" ]; then
    DRY_NET_ENV+=(-e "GH_PROXY=${GH_PROXY}")
fi

build_images() {
    info "Building Debian test image (BASE_IMAGE=${DEBIAN_BASE_IMAGE})..."
    docker build "${BUILD_EXTRA[@]}" \
        --build-arg "BASE_IMAGE=${DEBIAN_BASE_IMAGE}" \
        -f "$REPO_ROOT/tests/Dockerfile.debian" -t singbox-auto-test:debian "$REPO_ROOT"

    info "Building Alpine preinstalled test image (BASE_IMAGE=${ALPINE_BASE_IMAGE}, PREINSTALL_DEPS=1)..."
    docker build "${BUILD_EXTRA[@]}" \
        --build-arg "BASE_IMAGE=${ALPINE_BASE_IMAGE}" \
        --build-arg PREINSTALL_DEPS=1 \
        -f "$REPO_ROOT/tests/Dockerfile.alpine" -t singbox-auto-test:alpine-ready "$REPO_ROOT"

    if [ "$DOCKER_TEST_MODE" = "all" ] || [ "$DOCKER_TEST_MODE" = "bootstrap" ]; then
        info "Building minimal Alpine test image (BASE_IMAGE=${ALPINE_BASE_IMAGE}, PREINSTALL_DEPS=0)..."
        docker build "${BUILD_EXTRA[@]}" \
            --build-arg "BASE_IMAGE=${ALPINE_BASE_IMAGE}" \
            --build-arg PREINSTALL_DEPS=0 \
            -f "$REPO_ROOT/tests/Dockerfile.alpine" -t singbox-auto-test:alpine-min "$REPO_ROOT"
    fi
}

run_unit_containers() {
    info "Running test-unit.sh inside Debian (${MEM_FLAGS[*]})..."
    docker run --rm "${MEM_FLAGS[@]}" \
        -v "${REPO_ROOT}:/workspace:ro" \
        "${EXTRA_MOUNTS[@]}" "${EXTRA_ENV[@]}" \
        singbox-auto-test:debian \
        bash /workspace/tests/test-unit.sh

    info "Running test-unit.sh inside Alpine BusyBox (${MEM_FLAGS[*]})..."
    docker run --rm "${MEM_FLAGS[@]}" \
        -v "${REPO_ROOT}:/workspace:ro" \
        "${EXTRA_MOUNTS[@]}" "${EXTRA_ENV[@]}" \
        singbox-auto-test:alpine-ready \
        bash /workspace/tests/test-unit.sh
}

run_dry_run_containers() {
    if [ "$SKIP_NET_TESTS" = "1" ]; then
        warn "SKIP_NET_TESTS=1; skipping online DRY_RUN=1 and bare-Alpine apk bootstrap checks."
        return 0
    fi

    info "Running DRY_RUN=1 E2E inside Debian (${MEM_FLAGS[*]})..."
    docker run --rm "${MEM_FLAGS[@]}" "${RUN_NET_EXTRA[@]}" \
        -v "${REPO_ROOT}:/workspace:ro" \
        -e DRY_RUN=1 \
        -e REGION=jp \
        -e CANDIDATE_LIMIT=4 \
        -e MAX_JOBS=3 \
        -e SNI_FALLBACK_ONLY=1 \
        "${DRY_NET_ENV[@]}" \
        singbox-auto-test:debian \
        bash /workspace/deploy-sb-sni.sh

    info "Running bare-Alpine POSIX sh bootstrap + DRY_RUN=1 E2E (${MEM_FLAGS[*]})..."
    docker run --rm "${MEM_FLAGS[@]}" "${RUN_NET_EXTRA[@]}" \
        -v "${REPO_ROOT}:/workspace:ro" \
        -e DRY_RUN=1 \
        -e REGION=jp \
        -e CANDIDATE_LIMIT=4 \
        -e MAX_JOBS=3 \
        -e SNI_FALLBACK_ONLY=1 \
        "${DRY_NET_ENV[@]}" \
        singbox-auto-test:alpine-min \
        sh /workspace/deploy-sb-sni.sh
}

main() {
    build_images
    case "$DOCKER_TEST_MODE" in
        unit)
            run_unit_containers
            ;;
        bootstrap)
            run_dry_run_containers
            ;;
        all)
            run_unit_containers
            run_dry_run_containers
            ;;
        *)
            err "Unknown DOCKER_TEST_MODE: $DOCKER_TEST_MODE (expected: all|unit|bootstrap)"
            exit 1
            ;;
    esac
    info "All requested Docker tests passed!"
}

main "$@"
