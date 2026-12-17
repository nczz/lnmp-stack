#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
UBUNTU=${LNMP_UPGRADE_UBUNTU:-24.04}
PLATFORM=${LNMP_UPGRADE_PLATFORM:-linux/amd64}
KEEP_CONTAINER=${LNMP_E2E_KEEP_CONTAINER:-0}
RUN_FAULT=${LNMP_UPGRADE_FAULT:-}
CONTAINER_PREFIX=${LNMP_UPGRADE_CONTAINER:-lnmp-upgrade-e2e-$$}
CONTAINERS=()

case "$UBUNTU" in
    22.04) UBUNTU_IMAGE='ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb' ;;
    24.04) UBUNTU_IMAGE='ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391' ;;
    26.04) UBUNTU_IMAGE='ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd' ;;
    *) printf 'FAIL: unsupported Ubuntu fixture: %s\n' "$UBUNTU" >&2; exit 1 ;;
esac
case "$PLATFORM" in
    linux/amd64 | linux/arm64) ;;
    *) printf 'FAIL: unsupported Docker platform: %s\n' "$PLATFORM" >&2; exit 1 ;;
esac
[[ -n "$RUN_FAULT" ]] || { [[ "$UBUNTU" == 24.04 ]] && RUN_FAULT=1 || RUN_FAULT=0; }
IMAGE=${LNMP_UPGRADE_IMAGE:-lnmp-stack-upgrade-e2e:${UBUNTU}}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

print_diagnostics() {
    local container=$1
    printf '\n=== %s systemd state ===\n' "$container" >&2
    docker exec "$container" systemctl --failed --no-pager >&2 2>/dev/null || true
    printf '\n=== %s Nginx status ===\n' "$container" >&2
    docker exec "$container" systemctl status nginx --no-pager >&2 2>/dev/null || true
    printf '\n=== %s Nginx journal ===\n' "$container" >&2
    docker exec "$container" journalctl -u nginx -n 100 --no-pager >&2 2>/dev/null || true
    printf '\n=== %s Nginx error log ===\n' "$container" >&2
    docker exec "$container" tail -n 100 /usr/local/nginx/logs/error.log >&2 2>/dev/null || true
    printf '\n=== %s upgrade logs ===\n' "$container" >&2
    docker exec "$container" sh -c 'tail -n 120 /var/log/lnmp/upgrade-*.log 2>/dev/null' >&2 2>/dev/null || true
}

cleanup() {
    local rc=$? container
    trap - EXIT
    if (( rc != 0 )); then
        for container in "${CONTAINERS[@]}"; do
            print_diagnostics "$container"
        done
    fi
    if [[ "$KEEP_CONTAINER" == 1 ]]; then
        printf 'Containers retained for inspection: %s\n' "${CONTAINERS[*]}" >&2
    else
        for container in "${CONTAINERS[@]}"; do
            docker rm -f "$container" >/dev/null 2>&1 || true
        done
    fi
    exit "$rc"
}
trap cleanup EXIT

wait_ready() {
    local container=$1 state=''
    for _ in $(seq 1 120); do
        docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null | grep -qx true \
            || fail "systemd container exited during startup: ${container}"
        state=$(docker exec "$container" systemctl is-system-running 2>/dev/null || true)
        case "$state" in
            running|degraded) return 0 ;;
        esac
        sleep 1
    done
    fail "systemd did not become ready in ${container} (state: ${state:-unknown})"
}

start_container() {
    local container=$1
    docker run --detach \
        --name "$container" \
        --hostname lnmp-upgrade-e2e \
        --platform "$PLATFORM" \
        --privileged \
        --cgroupns=private \
        --tmpfs /run \
        --tmpfs /run/lock \
        "$IMAGE" >/dev/null
    CONTAINERS+=("$container")
    wait_ready "$container"
}

command -v docker >/dev/null 2>&1 || fail 'docker is required'
docker info >/dev/null 2>&1 || fail 'Docker daemon is unavailable'
printf 'Building released-version upgrade image for Ubuntu %s on %s...\n' "$UBUNTU" "$PLATFORM"
docker build \
    --platform "$PLATFORM" \
    --build-arg "UBUNTU_IMAGE=${UBUNTU_IMAGE}" \
    --file "$REPO_DIR/tests/integration/upgrade/Dockerfile" \
    --tag "$IMAGE" \
    "$REPO_DIR"

success_container="${CONTAINER_PREFIX}-success"
start_container "$success_container"
docker exec "$success_container" \
    /opt/lnmp-stack-candidate/tests/integration/upgrade/verify-upgrade.sh success

printf 'Performing clean systemd shutdown and restart...\n'
docker exec "$success_container" systemctl poweroff >/dev/null 2>&1 || true
for _ in $(seq 1 60); do
    running=$(docker inspect --format '{{.State.Running}}' "$success_container" 2>/dev/null || true)
    [[ "$running" == false ]] && break
    sleep 1
done
[[ "${running:-}" == false ]] || fail 'systemd container did not stop cleanly'
docker start "$success_container" >/dev/null
wait_ready "$success_container"
docker exec "$success_container" \
    /opt/lnmp-stack-candidate/tests/integration/upgrade/after-reboot.sh

if [[ "$RUN_FAULT" == 1 ]]; then
    fault_container="${CONTAINER_PREFIX}-fault"
    start_container "$fault_container"
    docker exec "$fault_container" \
        /opt/lnmp-stack-candidate/tests/integration/upgrade/verify-upgrade.sh fault
fi

printf 'PASS: Ubuntu %s released-version upgrade integration completed\n' "$UBUNTU"
