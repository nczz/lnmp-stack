#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
IMAGE=${LNMP_E2E_IMAGE:-lnmp-stack-systemd-e2e:local}
CONTAINER=${LNMP_E2E_CONTAINER:-lnmp-systemd-e2e-$$}
KEEP_CONTAINER=${LNMP_E2E_KEEP_CONTAINER:-0}
CONTAINER_STARTED=0

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

print_diagnostics() {
    (( CONTAINER_STARTED == 1 )) || return 0
    printf '\n=== systemd state ===\n' >&2
    docker exec "$CONTAINER" systemctl --failed --no-pager >&2 2>/dev/null || true
    printf '\n=== Nginx status ===\n' >&2
    docker exec "$CONTAINER" systemctl status nginx --no-pager >&2 2>/dev/null || true
    printf '\n=== CrowdSec status ===\n' >&2
    docker exec "$CONTAINER" systemctl status crowdsec --no-pager >&2 2>/dev/null || true
    printf '\n=== Nginx and CrowdSec journal ===\n' >&2
    docker exec "$CONTAINER" journalctl -u nginx -u crowdsec -n 100 --no-pager \
        >&2 2>/dev/null || true
    printf '\n=== managed proxy-only table ===\n' >&2
    docker exec "$CONTAINER" nft list table inet lnmp_cloudflare_proxy \
        >&2 2>/dev/null || true
    printf '\n=== Nginx validation ===\n' >&2
    docker exec "$CONTAINER" /usr/local/nginx/sbin/nginx -t >&2 2>/dev/null || true
}

cleanup() {
    local rc=$?
    trap - EXIT
    if (( rc != 0 )); then
        print_diagnostics
    fi
    if (( CONTAINER_STARTED == 1 )); then
        if [[ "$KEEP_CONTAINER" == 1 ]]; then
            printf 'Container retained for inspection: %s\n' "$CONTAINER" >&2
        else
            docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT

command -v docker >/dev/null 2>&1 || fail 'docker is required'
docker info >/dev/null 2>&1 || fail 'Docker daemon is unavailable'

printf 'Building %s for linux/amd64...\n' "$IMAGE"
docker build \
    --platform linux/amd64 \
    --file "$REPO_DIR/tests/integration/systemd/Dockerfile" \
    --tag "$IMAGE" \
    "$REPO_DIR"

printf 'Starting privileged systemd container %s...\n' "$CONTAINER"
docker run --detach \
    --name "$CONTAINER" \
    --hostname lnmp-e2e \
    --platform linux/amd64 \
    --privileged \
    --cgroupns=private \
    --tmpfs /run \
    --tmpfs /run/lock \
    "$IMAGE" >/dev/null
CONTAINER_STARTED=1
state=''
for _ in $(seq 1 90); do
    docker inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -qx true \
        || fail 'systemd container exited during startup'
    state=$(docker exec "$CONTAINER" systemctl is-system-running 2>/dev/null || true)
    case "$state" in
        running|degraded) break ;;
    esac
    sleep 1
done
[[ "$state" == running || "$state" == degraded ]] \
    || fail "systemd did not become ready (state: ${state:-unknown})"

printf 'Running real service and network integration assertions...\n'
docker exec \
    --env LNMP_E2E_CLOUDFLARE="${LNMP_E2E_CLOUDFLARE:-1}" \
    "$CONTAINER" \
    /opt/lnmp-stack/tests/integration/systemd/verify.sh

printf 'PASS: privileged systemd/network integration completed\n'
