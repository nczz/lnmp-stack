#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" = "$2" ]] || fail "$3: expected '$1', got '$2'"; }
assert_line() { grep -Fqx -- "$1" "$2" || fail "$3: missing '$1'"; }
file_mode() {
    local mode
    if mode=$(stat -c '%a' "$1" 2>/dev/null); then printf '%s' "$mode"; else stat -f '%Lp' "$1"; fi
}

export CROWDSEC_CONFIG_DIR="${TEST_TMP}/etc/crowdsec"
export CROWDSEC_DATA_DIR="${TEST_TMP}/var/lib/crowdsec"
export CROWDSEC_PLUGIN_DIR="${TEST_TMP}/usr/lib/crowdsec/plugins"
export CROWDSEC_BIN="${TEST_TMP}/bin/crowdsec"
export CSCLI_BIN="${TEST_TMP}/bin/cscli"
export CROWDSEC_SERVICE_FILE="${TEST_TMP}/systemd/crowdsec.service"
export CROWDSEC_ROLE_FILE="${TEST_TMP}/state/crowdsec-role"
export CROWDSEC_LUA_DIR="${TEST_TMP}/lua/crowdsec"
export CROWDSEC_LUA_DATA_DIR="${TEST_TMP}/lua-data"
export CROWDSEC_BOUNCER_CONFIG="${TEST_TMP}/etc/crowdsec/bouncers/crowdsec-nginx-bouncer.conf"
export LNMP_NGINX_CONF_DIR="${TEST_TMP}/nginx"
export CROWDSEC_ENFORCEMENT_FILE="${LNMP_NGINX_CONF_DIR}/security/enforcement.d/crowdsec.conf"
export CROWDSEC_BACKUP_ROOT="${TEST_TMP}/backups"
export CROWDSEC_SYSTEMCTL="${TEST_TMP}/bin/systemctl"
export CROWDSEC_NGINX_BIN="${TEST_TMP}/bin/nginx"

# shellcheck source=/dev/null
source "${REPO_DIR}/versions.conf"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/crowdsec.sh"

for role in standalone controller node; do
    crowdsec_validate_role "$role" || fail "valid role rejected: ${role}"
done
set +e
crowdsec_validate_role invalid >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'invalid role code'
crowdsec_validate_url 'https://10.0.0.5:8080'
set +e
crowdsec_validate_url 'https://lapi.example.com:8080' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'hostname LAPI URL code'
set +e
crowdsec_validate_url 'https://user:secret@10.0.0.5:8080' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'credential-bearing URL code'
crowdsec_validate_listen '10.0.0.5:8080'
set +e
crowdsec_validate_listen '0.0.0.0:70000' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'invalid listen port code'
crowdsec_validate_role_listen controller '100.64.0.1:8080'
set +e
crowdsec_validate_role_listen controller '127.0.0.1:8080' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'controller loopback rejection code'

export FAKE_UFW_LOG="${TEST_TMP}/ufw.log"
ufw() {
    case "$*" in
        'status verbose')
            printf '%s\n' 'Status: active' 'Default: deny (incoming), allow (outgoing), disabled (routed)'
            ;;
        status) printf '%s\n' 'Status: active' ;;
        'status numbered')
            printf '%s\n' \
                '[ 1] 10.0.0.5 8080/tcp ALLOW IN 10.0.0.8/32 # lnmp-crowdsec-controller' \
                '[ 2] 10.0.0.5 8080/tcp DENY IN Anywhere # lnmp-crowdsec-controller-deny'
            ;;
        'insert '*)
            if [[ "${FAKE_UFW_SKIP:-0}" = 1 ]]; then
                printf '%s\n' 'Skipping inserting existing rule'
            else
                printf '%s\n' "$*" >> "$FAKE_UFW_LOG"
                if [[ "${FAKE_UFW_SIGNAL:-0}" = 1 \
                        && ! -e "${TEST_TMP}/ufw-signal-sent" ]]; then
                    : > "${TEST_TMP}/ufw-signal-sent"
                    kill -TERM "$CROWDSEC_UFW_OWNER_PID"
                fi
            fi
            ;;
        *)
            printf '%s\n' "$*" >> "$FAKE_UFW_LOG"
            if [[ "$*" = '--force delete '* && "${FAKE_UFW_DELETE_FAIL:-0}" = 1 ]]; then
                return 1
            fi
            ;;
    esac
}
FIREWALL_STATE="${TEST_TMP}/firewall-state"
_crowdsec_controller_firewall_preflight '10.0.0.5:8080' '10.0.0.8/32'
_crowdsec_controller_firewall_add '10.0.0.5:8080' "$FIREWALL_STATE" '10.0.0.8/32'
_crowdsec_controller_firewall_remove '10.0.0.5:8080' "$FIREWALL_STATE"
assert_line 'insert 1 deny proto tcp from any to 10.0.0.5 port 8080 comment lnmp-crowdsec-controller-deny' \
    "$FAKE_UFW_LOG" 'controller catch-all deny rule'
assert_line 'insert 1 allow proto tcp from 10.0.0.8/32 to 10.0.0.5 port 8080 comment lnmp-crowdsec-controller' \
    "$FAKE_UFW_LOG" 'source-restricted controller rule'
assert_line '--force delete allow proto tcp from 10.0.0.8/32 to 10.0.0.5 port 8080' \
    "$FAKE_UFW_LOG" 'controller allow rollback'
assert_line '--force delete deny proto tcp from any to 10.0.0.5 port 8080' \
    "$FAKE_UFW_LOG" 'controller deny rollback'
set +e
FAKE_UFW_DELETE_FAIL=1 _crowdsec_controller_firewall_remove \
    '10.0.0.5:8080' "$FIREWALL_STATE" >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'controller firewall rollback failure code'
SKIP_STATE="${TEST_TMP}/firewall-skip-state"
set +e
FAKE_UFW_SKIP=1 _crowdsec_controller_firewall_add \
    '10.0.0.5:8080' "$SKIP_STATE" '10.0.0.8/32' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'pre-existing UFW duplicate rejection code'
[[ ! -e "${SKIP_STATE}/deny" ]] || fail 'skipped UFW rule was incorrectly claimed'
SIGNAL_STATE="${TEST_TMP}/firewall-signal-state"
rm -f "${TEST_TMP}/ufw-signal-sent"
set +e
FAKE_UFW_SIGNAL=1 _crowdsec_controller_firewall_add \
    '10.0.0.5:8080' "$SIGNAL_STATE" '10.0.0.8/32' >/dev/null 2>&1
rc=$?
set -e
assert_eq 143 "$rc" 'signal-deferred UFW insert code'
[[ -f "${SIGNAL_STATE}/deny" ]] || fail 'interrupted UFW ownership was not recorded'
_crowdsec_controller_firewall_remove '10.0.0.5:8080' "$SIGNAL_STATE"
set +e
crowdsec_validate_node_cidr '0.0.0.0/0' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'Internet-wide controller CIDR rejection code'
printf '%s\n' 'url: https://10.0.0.5:8080/' 'login: node' 'password: secret' \
    > "${TEST_TMP}/machine.yaml"
crowdsec_validate_machine_credentials_target "${TEST_TMP}/machine.yaml" \
    'https://10.0.0.5:8080'
set +e
crowdsec_validate_machine_credentials_target "${TEST_TMP}/machine.yaml" \
    'https://10.0.0.6:8080' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'machine credential target mismatch code'
grep -Fq 'BindReadOnlyPaths=/home/wwwlogs' "${REPO_DIR}/conf/crowdsec/crowdsec.service" \
    || fail 'CrowdSec service cannot read Nginx logs'

mkdir -p "${TEST_TMP}/render"
crowdsec_render_config standalone '127.0.0.1:8080' "${TEST_TMP}/render/standalone.yaml"
crowdsec_render_config controller '10.0.0.5:8080' "${TEST_TMP}/render/controller.yaml"
crowdsec_render_config node '' "${TEST_TMP}/render/node.yaml"
assert_line '    listen_uri: 127.0.0.1:8080' "${TEST_TMP}/render/standalone.yaml" 'standalone listener'
assert_line '    listen_uri: 10.0.0.5:8080' "${TEST_TMP}/render/controller.yaml" 'controller listener'
if grep -Fq '  server:' "${TEST_TMP}/render/node.yaml"; then fail 'node config exposes local LAPI'; fi
assert_line "    credentials_path: ${CROWDSEC_CONFIG_DIR}/local_api_credentials.yaml" \
    "${TEST_TMP}/render/node.yaml" 'node credential path'
assert_eq 600 "$(file_mode "${TEST_TMP}/render/node.yaml")" 'rendered config mode'

BOUNCER_SOURCE="${TEST_TMP}/bouncer-source"
mkdir -p "${BOUNCER_SOURCE}/lua-mod/lib/plugins/crowdsec" "${BOUNCER_SOURCE}/lua-mod/templates"
printf '%s\n' 'return {}' > "${BOUNCER_SOURCE}/lua-mod/lib/crowdsec.lua"
printf '%s\n' 'ban' > "${BOUNCER_SOURCE}/lua-mod/templates/ban.html"
printf '%s\n' 'captcha' > "${BOUNCER_SOURCE}/lua-mod/templates/captcha.html"
# shellcheck disable=SC2218  # The sourced implementation is intentionally exercised before the local fake.
_crowdsec_install_bouncer "$BOUNCER_SOURCE" 'https://lapi.example.com:8080' \
    'abcdefghijklmnopqrstuvwxyz123456' 'http://127.0.0.1:7422'
assert_line 'API_URL=https://lapi.example.com:8080' "$CROWDSEC_BOUNCER_CONFIG" 'bouncer API URL'
assert_line 'API_KEY=abcdefghijklmnopqrstuvwxyz123456' "$CROWDSEC_BOUNCER_CONFIG" 'bouncer key'
assert_line 'MODE=stream' "$CROWDSEC_BOUNCER_CONFIG" 'stream mode'
assert_line 'APPSEC_FAILURE_ACTION=passthrough' "$CROWDSEC_BOUNCER_CONFIG" 'AppSec fail-open'
assert_eq 600 "$(file_mode "$CROWDSEC_BOUNCER_CONFIG")" 'bouncer config mode'
grep -Fq 'mode == "unmanaged"' "$CROWDSEC_ENFORCEMENT_FILE" || fail 'unmanaged bypass missing'
grep -Fq 'mode == "observe"' "$CROWDSEC_ENFORCEMENT_FILE" || fail 'observe bypass missing'
grep -Fq '/.well-known/acme-challenge/' "$CROWDSEC_ENFORCEMENT_FILE" || fail 'ACME bypass missing'
grep -Fq "crowdsec-nginx-bouncer/${CROWDSEC_NGINX_BOUNCER_VER}" \
    "$CROWDSEC_ENFORCEMENT_FILE" || fail 'bouncer version missing'

mkdir -p "${TEST_TMP}/fake-bin"
cat > "${TEST_TMP}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
cat > "$FAKE_CURL_CONFIG"
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
[[ "${FAKE_CURL_FAIL:-0}" != 1 ]]
EOF
chmod +x "${TEST_TMP}/fake-bin/curl"
export PATH="${TEST_TMP}/fake-bin:${PATH}"
export FAKE_CURL_CONFIG="${TEST_TMP}/curl.config"
export FAKE_CURL_LOG="${TEST_TMP}/curl.log"
# shellcheck disable=SC2218  # The sourced implementation is intentionally exercised before the local fake.
_crowdsec_verify_bouncer_key 'https://10.0.0.5:8080' \
    'abcdefghijklmnopqrstuvwxyz123456'
if grep -Fq 'abcdefghijklmnopqrstuvwxyz123456' "$FAKE_CURL_LOG"; then
    fail 'bouncer key leaked into curl arguments'
fi
assert_line 'header = "X-Api-Key: abcdefghijklmnopqrstuvwxyz123456"' \
    "$FAKE_CURL_CONFIG" 'secret-safe bouncer authentication probe'
grep -Fq -- '-q --noproxy * --config -' "$FAKE_CURL_LOG" \
    || fail 'curl probe did not disable user config and proxies'
mkdir -p "$(dirname "$CSCLI_BIN")" "${CROWDSEC_CONFIG_DIR}/hub"
printf '%s\n' original > "${CROWDSEC_CONFIG_DIR}/hub/marker"
printf '%s\n' 'common: {}' > "${CROWDSEC_CONFIG_DIR}/config.yaml"
cat > "$CSCLI_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CSCLI_LOG"
if [[ "$*" == *'hub update'* ]]; then printf '%s\n' changed > "$CROWDSEC_CONFIG_DIR/hub/marker"; fi
if [[ "$*" == *'hub upgrade'* && "${FAKE_HUB_FAIL:-0}" = 1 ]]; then exit 1; fi
if [[ "$*" == *'bouncers add'* ]]; then
    [[ -f "$FAKE_ENGINE_ACTIVE" ]] || exit 69
    printf '%s\n' 'abcdefghijklmnopqrstuvwxyz123456'
fi
exit 0
EOF
cat > "$CROWDSEC_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$CROWDSEC_SYSTEMCTL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SYSTEMCTL_LOG"
if [[ "$*" = 'restart crowdsec' ]]; then : > "$FAKE_ENGINE_ACTIVE"; fi
if [[ "$*" = 'reload crowdsec' && "${FAKE_RELOAD_FAIL:-0}" = 1 ]]; then exit 1; fi
exit 0
EOF
cat > "$CROWDSEC_NGINX_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$CSCLI_BIN" "$CROWDSEC_BIN" "$CROWDSEC_SYSTEMCTL" "$CROWDSEC_NGINX_BIN"
export FAKE_CSCLI_LOG="${TEST_TMP}/cscli.log"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"

export FAKE_ENGINE_ACTIVE="${TEST_TMP}/engine-active"
crowdsec_rules_update > "${TEST_TMP}/rules-success.out"
SUCCESS_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/rules-success.out")
assert_eq completed "$(cat "${SUCCESS_BACKUP}/status")" 'successful rules status'
assert_eq changed "$(cat "${CROWDSEC_CONFIG_DIR}/hub/marker")" 'successful rules content'

printf '%s\n' stable > "${CROWDSEC_CONFIG_DIR}/hub/marker"
export FAKE_HUB_FAIL=1
set +e
crowdsec_rules_update > "${TEST_TMP}/rules-fail.out" 2> "${TEST_TMP}/rules-fail.err"
rc=$?
set -e
unset FAKE_HUB_FAIL
assert_eq 75 "$rc" 'failed rules update code'
assert_eq stable "$(cat "${CROWDSEC_CONFIG_DIR}/hub/marker")" 'rules rollback content'
ROLLBACK_STATUS=$(find "$CROWDSEC_BACKUP_ROOT" -type f -name status -exec grep -l '^rolled-back$' {} + | tail -n 1)
[[ -n "$ROLLBACK_STATUS" ]] || fail 'rules rollback status missing'

printf '%s\n' stable > "${CROWDSEC_CONFIG_DIR}/hub/marker"
export FAKE_HUB_FAIL=1 FAKE_RELOAD_FAIL=1
set +e
crowdsec_rules_update > "${TEST_TMP}/rules-rollback-fail.out" \
    2> "${TEST_TMP}/rules-rollback-fail.err"
rc=$?
set -e
unset FAKE_HUB_FAIL FAKE_RELOAD_FAIL
assert_eq 75 "$rc" 'failed rollback update code'
ROLLBACK_FAILED_STATUS=$(find "$CROWDSEC_BACKUP_ROOT" -type f -name status \
    -exec grep -l '^rollback-failed$' {} + | tail -n 1)
[[ -n "$ROLLBACK_FAILED_STATUS" ]] || fail 'rules rollback failure status missing'

set +e
crowdsec_allow_add 'not-an-ip' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'invalid allowlist value code'
crowdsec_allow_add '192.0.2.0/24' >/dev/null
if ! grep -Fq 'allowlists add lnmp-good-actors 192.0.2.0/24' "$FAKE_CSCLI_LOG"; then
    fail 'valid allowlist value not dispatched'
fi
mkdir -p "$(dirname "$CROWDSEC_ROLE_FILE")"
printf '%s\n' node > "$CROWDSEC_ROLE_FILE"
set +e
crowdsec_allow_add '192.0.2.1' > "${TEST_TMP}/node-allow.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'node allowlist rejection code'
printf '%s\n' standalone > "$CROWDSEC_ROLE_FILE"


# A locally generated bouncer key requires a running LAPI. Exercise the install
# ordering with archive and filesystem mutations replaced by deterministic fakes.
download_src() { return 0; }
_crowdsec_install_preflight() { return 0; }
_crowdsec_install_dependencies() { return 0; }
# shellcheck disable=SC2329  # Invoked by crowdsec_install in its subshell.
_crowdsec_install_engine_files() { printf '%s\n' engine-files >> "${TEST_TMP}/install-order"; }
_crowdsec_install_hub() { printf '%s\n' hub >> "${TEST_TMP}/install-order"; }
_crowdsec_install_bouncer() {
    [[ "$3" = 'abcdefghijklmnopqrstuvwxyz123456' ]] || return 1
    printf '%s\n' bouncer >> "${TEST_TMP}/install-order"
}
record_installed_version() { return 0; }
_crowdsec_verify_bouncer_key() { return 0; }
tar() {
    local archive="$2" destination="$4"
    if [[ "$archive" = *nginx-bouncer* ]]; then
        mkdir -p "${destination}/crowdsec-nginx-bouncer-v${CROWDSEC_NGINX_BOUNCER_VER}/lua-mod/lib"
    else
        mkdir -p "${destination}/crowdsec-v${CROWDSEC_VER}/cmd/crowdsec"
        : > "${destination}/crowdsec-v${CROWDSEC_VER}/cmd/crowdsec/crowdsec"
        chmod +x "${destination}/crowdsec-v${CROWDSEC_VER}/cmd/crowdsec/crowdsec"
    fi
}
rm -f "$FAKE_ENGINE_ACTIVE"
crowdsec_install standalone 127.0.0.1:8080 '' '' '' > "${TEST_TMP}/install.out"
assert_line 'restart crowdsec' "$FAKE_SYSTEMCTL_LOG" 'engine starts before local bouncer registration'
assert_line bouncer "${TEST_TMP}/install-order" 'bouncer install completed'

_crowdsec_install_engine_files() {
    kill -TERM "$BASHPID"
}
_crowdsec_remove_install() {
    : > "${TEST_TMP}/interrupt-cleanup"
}
rm -f "${TEST_TMP}/interrupt-cleanup"
set +e
crowdsec_install standalone 127.0.0.1:8080 '' '' '' > "${TEST_TMP}/interrupt.out" 2>&1
rc=$?
set -e
assert_eq 143 "$rc" 'interrupted install code'
[[ -f "${TEST_TMP}/interrupt-cleanup" ]] || fail 'interrupted install cleanup missing'
set +e
env LNMP_ASSUME_YES=1 bash "${REPO_DIR}/tools/crowdsec.sh" install \
    --role controller --listen 10.0.0.5:8080 > "${TEST_TMP}/cli-controller.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'controller source CIDR requirement code'
set +e
env LNMP_ASSUME_YES=1 bash "${REPO_DIR}/tools/crowdsec.sh" install --role invalid \
    > "${TEST_TMP}/cli-invalid.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'CLI invalid role code'

echo 'crowdsec core behavior tests passed'
