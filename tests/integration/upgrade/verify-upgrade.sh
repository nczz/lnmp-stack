#!/usr/bin/env bash
set -euo pipefail
umask 022

readonly RELEASE_ROOT=/opt/lnmp-stack
readonly CANDIDATE_ROOT=/opt/lnmp-stack-candidate
readonly NGINX=/usr/local/nginx/sbin/nginx
readonly HOST=upgrade.e2e.test
readonly MANIFEST=/tmp/lnmp-upgrade-preservation.manifest
readonly MODE=${1:-success}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

http_body() {
    curl --fail --silent --show-error --max-time 3 \
        -H "Host: ${HOST}" http://127.0.0.1/
}

snapshot_path() {
    local path=$1 metadata digest
    metadata=$(stat -c '%a:%u:%g:%F' "$path")
    if [[ -L "$path" ]]; then
        digest="link:$(readlink "$path")"
    elif [[ -f "$path" ]]; then
        digest=$(sha256sum "$path" | cut -d' ' -f1)
    else
        digest='directory'
    fi
    printf '%s\t%s\t%s\n' "$path" "$metadata" "$digest"
}

write_manifest() {
    : > "$MANIFEST"
    while IFS= read -r path; do
        snapshot_path "$path" >> "$MANIFEST"
    done <<'EOF'
/opt/lnmp-stack/lnmp.conf.local
/usr/local/nginx/conf/nginx.conf
/usr/local/nginx/conf/vhost/upgrade.e2e.test.conf
/usr/local/nginx/conf/ssl/upgrade.e2e.test/key.pem
/usr/local/nginx/conf/ssl/upgrade.e2e.test/fullchain.pem
/home/wwwroot/upgrade.e2e.test/index.html
/home/wwwroot/upgrade.e2e.test/slow.bin
/home/wwwroot/upgrade.e2e.test/current
/etc/systemd/system/nginx.service
/etc/systemd/system/nginx.service.d/10-upgrade-e2e.conf
EOF
}

assert_manifest() {
    local expected actual path metadata digest
    while IFS=$'\t' read -r path metadata digest; do
        expected="${path}"$'\t'"${metadata}"$'\t'"${digest}"
        actual=$(snapshot_path "$path")
        [[ "$actual" == "$expected" ]] \
            || fail "operator-owned path changed: ${path}"
    done < "$MANIFEST"
}

start_traffic() {
    local state_dir=$1
    install -d -m 0700 "$state_dir"
    : > "${state_dir}/run-small"
    : > "${state_dir}/run-large"
    (
        while [[ -e "${state_dir}/run-small" ]]; do
            if ! http_body | grep -Fqx 'released-version-response'; then
                printf 'small request failed\n' >> "${state_dir}/failures"
            fi
            sleep 0.05
        done
    ) &
    SMALL_TRAFFIC_PID=$!
    (
        local end_master transfer_pid started_old
        while [[ -e "${state_dir}/run-large" ]]; do
            output=$(mktemp "${state_dir}/large.XXXXXX")
            started_old=0
            curl --fail --silent --show-error --max-time 150 --limit-rate 64k \
                -H "Host: ${HOST}" \
                --output "$output" http://127.0.0.1/slow.bin &
            transfer_pid=$!
            while kill -0 "$transfer_pid" 2>/dev/null; do
                if [[ -s "$output" \
                    && "$(cat /usr/local/nginx/logs/nginx.pid)" == "$old_master" ]]; then
                    started_old=1
                    : > "${state_dir}/old-transfer-active"
                    break
                fi
                sleep 0.02
            done
            if wait "$transfer_pid" \
                && [[ "$(sha256sum "$output" | cut -d' ' -f1)" \
                    == "${SLOW_SHA256}" ]]; then
                end_master=$(cat /usr/local/nginx/logs/nginx.pid)
                if (( started_old == 1 )) && [[ "$end_master" != "$old_master" ]]; then
                    printf '.\n' >> "${state_dir}/spanning-completed"
                fi
            else
                printf 'large transfer failed\n' >> "${state_dir}/failures"
            fi
            rm -f "$output"
            printf '.\n' >> "${state_dir}/large-completed"
        done
    ) &
    LARGE_TRAFFIC_PID=$!
}
wait_for_old_transfer() {
    local state_dir=$1
    for _ in $(seq 1 500); do
        [[ -e "${state_dir}/old-transfer-active" ]] && return 0
        sleep 0.02
    done
    fail 'throttled transfer did not receive data from the released Nginx master'
}


stop_traffic() {
    local state_dir=$1
    rm -f "${state_dir}/run-small" "${state_dir}/run-large"
    wait "$SMALL_TRAFFIC_PID"
    wait "$LARGE_TRAFFIC_PID"
    [[ ! -s "${state_dir}/failures" ]] \
        || fail "traffic failed during ${MODE} upgrade"
    [[ -s "${state_dir}/large-completed" ]] \
        || fail 'no throttled transfer completed during upgrade'
    if [[ "$MODE" == success ]]; then
        [[ -s "${state_dir}/spanning-completed" ]] \
            || fail 'no throttled transfer spanned the Nginx binary switch'
    fi
}

install_candidate_tree() {
    rsync -a --delete \
        --exclude lnmp.conf.local \
        --exclude src/ \
        "${CANDIDATE_ROOT}/" "${RELEASE_ROOT}/"
    chmod 0600 "${RELEASE_ROOT}/lnmp.conf.local"
}

assert_version_state() {
    local old_unchanged current_unchanged key expected
    old_unchanged=$(printf '%s\n' "$old_version_state" \
        | grep -Ev '^(NGINX|LUAJIT|LUA_NGINX_MODULE|LUA_RESTY_CORE|LUA_RESTY_LRUCACHE|NGX_DEVEL_KIT)=' \
        || true)
    current_unchanged=$(grep -Ev \
        '^(NGINX|LUAJIT|LUA_NGINX_MODULE|LUA_RESTY_CORE|LUA_RESTY_LRUCACHE|NGX_DEVEL_KIT)=' \
        /var/lib/lnmp/installed-versions || true)
    [[ "$current_unchanged" == "$old_unchanged" ]] \
        || fail 'Nginx upgrade changed unrelated installed-version records'
    awk -F= 'seen[$1]++ { exit 1 }' /var/lib/lnmp/installed-versions \
        || fail 'Nginx upgrade created duplicate installed-version records'
    while IFS='=' read -r key expected; do
        grep -Fqx "${key}=${expected}" /var/lib/lnmp/installed-versions \
            || fail "Nginx upgrade did not record ${key}=${expected}"
    done <<EOF
NGINX=${NGINX_VER}
LUAJIT=${LUAJIT_VER}
LUA_NGINX_MODULE=${LUA_NGINX_MODULE_VER}
LUA_RESTY_CORE=${LUA_RESTY_CORE_VER}
LUA_RESTY_LRUCACHE=${LUA_RESTY_LRUCACHE_VER}
NGX_DEVEL_KIT=${NGX_DEVEL_KIT_VER}
EOF
}

start_worker_failure_injector() {
    local state_dir=$1
    rm -f "${state_dir}/stop-worker-fault" "${state_dir}/worker-fault-triggered"
    (
        local candidate
        local -a children=()
        while [[ ! -e "${state_dir}/stop-worker-fault" ]]; do
            candidate=$(cat /usr/local/nginx/logs/nginx.pid 2>/dev/null || true)
            if [[ "$candidate" =~ ^[0-9]+$ && "$candidate" != "$old_master" ]]; then
                mapfile -t children < <(pgrep -P "$candidate" || true)
                if (( ${#children[@]} > 0 )) \
                    && kill -KILL "${children[@]}" 2>/dev/null; then
                    : > "${state_dir}/worker-fault-triggered"
                fi
            fi
            sleep 0.05
        done
    ) &
    FAULT_INJECTOR_PID=$!
}

stop_worker_failure_injector() {
    local state_dir=$1
    : > "${state_dir}/stop-worker-fault"
    wait "$FAULT_INJECTOR_PID"
    FAULT_INJECTOR_PID=''
    [[ -e "${state_dir}/worker-fault-triggered" ]] \
        || fail 'replacement worker fault injector never triggered'
}

assert_no_candidate_lua_runtime() {
    local pattern path
    local -a patterns=(
        '/usr/local/bin/luajit*'
        '/usr/local/include/luajit-*'
        '/usr/local/lib/libluajit*'
        '/usr/local/lib/pkgconfig/luajit.pc'
        '/usr/local/share/luajit-*'
        '/usr/local/share/lua/5.1'
        '/usr/local/share/man/man1/luajit.1'
    )
    for pattern in "${patterns[@]}"; do
        while IFS= read -r path; do
            [[ -n "$path" ]] || continue
            fail "rollback retained candidate Lua runtime path: ${path}"
        done < <(compgen -G "$pattern" || true)
    done
}

exercise_lua_runtime() {
    local file=/usr/local/nginx/conf/vhost/zz-upgrade-e2e-lua.conf
    local passed=0
    "$NGINX" -V 2>&1 \
        | grep -E -- '--add-module=[^ ]*lua-nginx-module-' >/dev/null \
        || fail 'upgraded Nginx binary does not include lua-nginx-module'
    cat > "$file" <<'EOF'
server {
    listen 127.0.0.1:18081;
    server_name upgrade-lua.e2e.test;
    location = /e2e-lua {
        content_by_lua_block {
            ngx.say("candidate-lua-runtime")
        }
    }
}
EOF
    if "$NGINX" -t && "$NGINX" -s reload; then
        for _ in $(seq 1 30); do
            if curl --fail --silent --show-error --max-time 2 \
                http://127.0.0.1:18081/e2e-lua \
                | grep -Fqx 'candidate-lua-runtime'; then
                passed=1
                break
            fi
            sleep 1
        done
    fi
    rm -f "$file"
    "$NGINX" -t && "$NGINX" -s reload \
        || fail 'failed to remove temporary Lua runtime probe'
    (( passed == 1 )) || fail 'upgraded Lua request path did not respond'
}

[[ "$MODE" == success || "$MODE" == fault ]] || fail "unknown verifier mode: $MODE"
[[ $(id -u) -eq 0 ]] || fail 'upgrade verifier must run as root'
[[ $(ps -p 1 -o comm=) == systemd ]] || fail 'PID 1 is not systemd'
"${CANDIDATE_ROOT}/tests/integration/upgrade/prepare-release.sh"

SLOW_SHA256=$(sha256sum /home/wwwroot/upgrade.e2e.test/slow.bin | cut -d' ' -f1)
old_master=$(cat /usr/local/nginx/logs/nginx.pid)
old_binary_sha=$(sha256sum "$NGINX" | cut -d' ' -f1)
old_build=$("$NGINX" -V 2>&1)
old_version_state=$(cat /var/lib/lnmp/installed-versions)
install_candidate_tree
# shellcheck source=/dev/null
source "${RELEASE_ROOT}/versions.conf"

FAULT_INJECTOR_PID=''
write_manifest

plan=$(lnmp upgrade plan)
printf '%s\n' "$plan"
printf '%s\n' "$plan" | grep -E '^nginx[[:space:]].*[[:space:]]OUTDATED[[:space:]]' >/dev/null \
    || fail 'released Nginx was not classified OUTDATED for candidate Lua runtime'

traffic_dir=$(mktemp -d /tmp/lnmp-upgrade-traffic.XXXXXX)
cleanup_verifier() {
    rm -f "${traffic_dir}/run-small" "${traffic_dir}/run-large"
    if [[ -n "$FAULT_INJECTOR_PID" ]]; then
        kill "$FAULT_INJECTOR_PID" 2>/dev/null || true
        wait "$FAULT_INJECTOR_PID" 2>/dev/null || true
    fi
    rm -rf "$traffic_dir"
}
trap cleanup_verifier EXIT
SMALL_TRAFFIC_PID=''
LARGE_TRAFFIC_PID=''
start_traffic "$traffic_dir"
wait_for_old_transfer "$traffic_dir"
if [[ "$MODE" == fault ]]; then
    start_worker_failure_injector "$traffic_dir"
fi

if [[ "$MODE" == success ]]; then
    lnmp --yes upgrade apply nginx
    stop_traffic "$traffic_dir"
    new_master=$(cat /usr/local/nginx/logs/nginx.pid)
    [[ "$new_master" != "$old_master" ]] \
        || fail 'successful hot upgrade retained the old master PID'
    systemctl is-active --quiet nginx
    "$NGINX" -t
    http_body | grep -Fqx 'released-version-response' \
        || fail 'upgraded vhost response changed'
    assert_manifest
    assert_version_state
    [[ -f /usr/local/share/lua/5.1/resty/core.lua ]] \
        || fail 'lua-resty-core runtime is absent after upgrade'
    [[ -f /usr/local/share/lua/5.1/resty/lrucache.lua ]] \
        || fail 'lua-resty-lrucache runtime is absent after upgrade'
    exercise_lua_runtime
    plan=$(lnmp upgrade plan)
    printf '%s\n' "$plan" | grep -E '^nginx[[:space:]].*[[:space:]]CURRENT[[:space:]]' >/dev/null \
        || fail 'Nginx did not become CURRENT after upgrade'
    find /var/backups/lnmp -mindepth 2 -maxdepth 2 -name status \
        -exec grep -Fqx completed {} \; -print | grep -q . \
        || fail 'completed upgrade status evidence was not retained'
    install -d -m 0755 /var/lib/lnmp
    cp "$MANIFEST" /var/lib/lnmp/upgrade-e2e-preservation.manifest
    printf '%s\n' "$SLOW_SHA256" > /var/lib/lnmp/upgrade-e2e-slow.sha256
    printf 'success\n' > /var/lib/lnmp/upgrade-e2e-complete
    printf 'PASS: released-version hot upgrade preserved traffic and operator state\n'
    exit 0
fi

set +e
lnmp --yes upgrade apply nginx > /tmp/lnmp-upgrade-fault.log 2>&1
upgrade_rc=$?
set -e
stop_worker_failure_injector "$traffic_dir"
stop_traffic "$traffic_dir"
(( upgrade_rc != 0 )) || fail 'fault-injected Nginx upgrade unexpectedly succeeded'
printf '%s\n' "$old_binary_sha  $NGINX" | sha256sum --check --status \
    || fail 'rollback did not restore the released Nginx binary'
[[ "$(cat /usr/local/nginx/logs/nginx.pid)" == "$old_master" ]] \
    || fail 'rollback replaced the healthy released Nginx master'
[[ "$("$NGINX" -V 2>&1)" == "$old_build" ]] \
    || fail 'rollback did not restore the released Nginx build'
[[ "$(cat /var/lib/lnmp/installed-versions)" == "$old_version_state" ]] \
    || fail 'rollback did not restore installed-version state'
assert_no_candidate_lua_runtime
assert_manifest
find /var/backups/lnmp -mindepth 2 -maxdepth 2 -name status \
    -exec grep -Fqx rolled-back {} \; -print | grep -q . \
    || fail 'rollback status evidence was not retained'
systemctl is-active --quiet nginx
http_body | grep -Fqx 'released-version-response' \
    || fail 'released vhost failed after rollback'
printf 'PASS: replacement worker failure triggered complete runtime rollback\n'
