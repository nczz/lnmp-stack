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
export CLOUDFLARE_NGINX_BIN="$CROWDSEC_NGINX_BIN"
export CLOUDFLARE_SYSTEMCTL="$CROWDSEC_SYSTEMCTL"
export CLOUDFLARE_REAL_IP_FILE="${TEST_TMP}/nginx/security/edge.d/cloudflare-real-ip.conf"
export CROWDSEC_RULES_UPDATE_SERVICE_FILE="${TEST_TMP}/systemd/lnmp-crowdsec-rules-update.service"
export CROWDSEC_RULES_UPDATE_TIMER_FILE="${TEST_TMP}/systemd/lnmp-crowdsec-rules-update.timer"
export CROWDSEC_RULES_UPDATE_STATE_FILE="${TEST_TMP}/state/crowdsec-rules-update.state"
export CROWDSEC_RULES_UPDATE_LOCK_FILE="${TEST_TMP}/run/crowdsec-rules-update.lock"

# shellcheck source=/dev/null
source "${REPO_DIR}/versions.conf"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/cloudflare.sh"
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
printf '%s\n' 'controller:' '  url: https://10.0.0.6:8080' \
    'url: https://10.0.0.5:8080' 'login: node' > "${TEST_TMP}/machine-nested-url.yaml"
set +e
crowdsec_validate_machine_credentials_target "${TEST_TMP}/machine-nested-url.yaml" \
    'https://10.0.0.5:8080' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'nested machine credential URL rejection code'
printf '%s\n' 'url: https://10.0.0.5:8080' 'url: https://10.0.0.5:8080/' \
    'login: node' > "${TEST_TMP}/machine-duplicate-url.yaml"
set +e
crowdsec_validate_machine_credentials_target "${TEST_TMP}/machine-duplicate-url.yaml" \
    'https://10.0.0.5:8080' >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'duplicate machine credential URL rejection code'
grep -Fq 'ProtectHome=tmpfs' "${REPO_DIR}/conf/crowdsec/crowdsec.service" \
    || fail 'CrowdSec service does not selectively expose Nginx logs'
grep -Fq 'BindReadOnlyPaths=/home/wwwlogs' "${REPO_DIR}/conf/crowdsec/crowdsec.service" \
    || fail 'CrowdSec service cannot read Nginx logs'

HUB_INSTALL_LOG="${TEST_TMP}/hub-install.log"
_crowdsec_run_cscli() { printf '%s\n' "$*" >> "$HUB_INSTALL_LOG"; }
# shellcheck disable=SC2218  # The sourced implementation is intentionally exercised before reloading it.
_crowdsec_install_hub
assert_line 'parsers install crowdsecurity/syslog-logs' "$HUB_INSTALL_LOG" \
    'raw Nginx log parser install'
assert_line 'collections install crowdsecurity/appsec-wordpress' "$HUB_INSTALL_LOG" \
    'WordPress AppSec collection install'
assert_line 'collections install crowdsecurity/wordpress' "$HUB_INSTALL_LOG" \
    'WordPress behavior collection install'
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/crowdsec.sh"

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
mkdir -p "${TEST_TMP}/lua/5.1"
: > "${TEST_TMP}/lua/5.1/cjson.so"
# shellcheck disable=SC2218  # The sourced implementation is intentionally exercised before the local fake.
_crowdsec_install_bouncer "$BOUNCER_SOURCE" 'https://lapi.example.com:8080' \
    'abcdefghijklmnopqrstuvwxyz123456' 'http://127.0.0.1:7422' "${TEST_TMP}/lua/5.1"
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
grep -Fq "lua_package_cpath '${TEST_TMP}/lua/5.1/?.so;;';" \
    "$CROWDSEC_ENFORCEMENT_FILE" || fail 'lua-cjson module path missing'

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
mkdir -p "$(dirname "$CSCLI_BIN")" "${CROWDSEC_CONFIG_DIR}/hub" \
    "${CROWDSEC_CONFIG_DIR}/scenarios" "$CROWDSEC_DATA_DIR"
printf '%s\n' original > "${CROWDSEC_CONFIG_DIR}/hub/marker"
printf '%s\n' original > "${CROWDSEC_CONFIG_DIR}/hub/.index.json"
printf '%s\n' original > "${CROWDSEC_CONFIG_DIR}/scenarios/marker"
printf '%s\n' original > "${CROWDSEC_DATA_DIR}/marker"
printf '%s\n' 'common: {}' > "${CROWDSEC_CONFIG_DIR}/config.yaml"
cat > "$CSCLI_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CSCLI_LOG"
parser_state="${CROWDSEC_CONFIG_DIR}/hub/syslog-parser-installed"
wordpress_appsec_state="${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed"
wordpress_behavior_state="${CROWDSEC_CONFIG_DIR}/hub/wordpress-installed"
if [[ "$*" == *'parsers inspect crowdsecurity/syslog-logs'* ]]; then
    [[ -f "$parser_state" ]]
    exit
fi
if [[ "$*" == *'parsers install crowdsecurity/syslog-logs'* ]]; then
    : > "$parser_state"
fi
if [[ "$*" == *'collections install crowdsecurity/appsec-wordpress'* ]]; then
    [[ "${FAKE_WORDPRESS_COLLECTION_INSTALL_FAIL:-0}" != 1 ]] || exit 1
    : > "$wordpress_appsec_state"
fi
if [[ "$*" == *'collections install crowdsecurity/wordpress'* ]]; then
    : > "$wordpress_behavior_state"
fi
if [[ "$*" == *'hub list --status installed --full -o raw'* ]]; then
    printf '%s\n' \
        'name,status,version,description,type' \
        'crowdsecurity/syslog-logs,enabled,1.0,,parsers' \
        'crowdsecurity/nginx,enabled,1.0,,collections' \
        'crowdsecurity/appsec-virtual-patching,enabled,1.0,,collections' \
        'crowdsecurity/appsec-generic-rules,enabled,1.0,,collections' \
        'crowdsecurity/whitelist-good-actors,enabled,1.0,,collections'
    if [[ -f "$wordpress_appsec_state" ]]; then
        printf '%s\n' 'crowdsecurity/appsec-wordpress,enabled,1.0,,collections'
    fi
    if [[ -f "$wordpress_behavior_state" ]]; then
        printf '%s\n' 'crowdsecurity/wordpress,enabled,1.0,,collections'
    fi
    exit
fi
if [[ "$*" == *'hub update'* ]]; then
    if [[ "${FAKE_HUB_UPDATE_FAIL:-0}" = 1 ]]; then
        printf '%s\n' incomplete > "$CROWDSEC_CONFIG_DIR/hub/.index.json"
        exit 1
    fi
    if [[ "${FAKE_HUB_INDEX_CHANGE:-1}" = 1 ]]; then
        count=0
        [[ ! -f "$FAKE_HUB_UPDATE_COUNT" ]] || count=$(cat "$FAKE_HUB_UPDATE_COUNT")
        count=$((count + 1))
        printf '%s\n' "$count" > "$FAKE_HUB_UPDATE_COUNT"
        printf 'index-%s\n' "$count" > "$CROWDSEC_CONFIG_DIR/hub/.index.json"
    fi
fi
if [[ "$*" == *'hub upgrade'* ]]; then
    printf '%s\n' changed > "$CROWDSEC_CONFIG_DIR/hub/marker"
    rm -f "$CROWDSEC_CONFIG_DIR/scenarios/marker"
    printf '%s\n' changed > "$CROWDSEC_DATA_DIR/marker"
    if [[ "${FAKE_HUB_FAIL:-0}" = 1 ]]; then exit 1; fi
fi
if [[ "$*" == *'capi register -f '* ]]; then
    [[ "${FAKE_CAPI_REGISTER_FAIL:-0}" != 1 ]] || exit 1
    target="${*: -1}"
    [[ "${FAKE_CAPI_REGISTER_EMPTY:-0}" = 1 ]] \
        || printf '%s\n' 'url: https://api.crowdsec.net/' 'login: fake-machine' \
            'password: fake-secret' > "$target"
    exit 0
fi
if [[ "$*" == *'capi status'* ]]; then
    [[ "${FAKE_CAPI_STATUS_FAIL:-0}" != 1 ]] || exit 1
    printf '%s\n' 'You can successfully interact with Central API (CAPI)'
    exit 0
fi
if [[ "$*" == *'decisions delete'* ]]; then
    [[ "${FAKE_DECISIONS_DELETE_FAIL:-0}" != 1 ]] || exit 1
    exit 0
fi
if [[ "$*" == *'decisions list --all --origin '*' -o json'* ]]; then
    [[ "${FAKE_DECISIONS_LIST_FAIL:-0}" != 1 ]] || exit 1
    origin=$(sed -E 's/.*--origin ([^ ]+) .*/\1/' <<< "$*")
    case "${FAKE_DECISIONS_LIST:-empty}" in
        mixed)
            # The same address is banned locally and by the Central API: a
            # combined listing would deduplicate one of them away.
            case "$origin" in
                CAPI) printf '%s\n' '[{"decisions":[' \
                    '{"origin":"CAPI","scope":"Ip","value":"198.51.100.1"},' \
                    '{"origin":"CAPI","scope":"Ip","value":"192.0.2.9"},' \
                    '{"origin":"CAPI","scope":"Range","value":"203.0.113.0/24"}]}]' ;;
                crowdsec) printf '%s\n' '[{"decisions":[' \
                    '{"origin":"crowdsec","scope":"Ip","value":"192.0.2.9"}]}]' ;;
                *) printf '[]\n' ;;
            esac
            ;;
        null) printf 'null\n' ;;
        *) printf '[]\n' ;;
    esac
    exit 0
fi
if [[ "$*" == *'allowlists list -o raw'* ]]; then
    [[ "${FAKE_ALLOWLIST_API_FAIL:-0}" != 1 ]] || exit 1
    printf '%s\n' 'name,description,created_at,updated_at,console_managed,size'
    [[ "${FAKE_ALLOWLIST:-absent}" = absent ]] \
        || printf '%s\n' 'lnmp-good-actors,d,2026-12-31T00:00:00Z,2026-12-31T00:00:00Z,false,1' \
               'other-list,d,2026-12-31T00:00:00Z,2026-12-31T00:00:00Z,false,9'
    exit 0
fi
if [[ "$*" == *'allowlists inspect lnmp-good-actors -o raw'* ]]; then
    case "${FAKE_ALLOWLIST:-absent}" in
        absent) exit 1 ;;
        empty) printf '%s\n' 'name,description,value,comment,expiration,created_at,console_managed' ;;
        many)
            printf '%s\n' 'name,description,value,comment,expiration,created_at,console_managed'
            for i in $(seq 1 25); do
                printf 'lnmp-good-actors,d,192.0.2.%s,c,never,2026-12-31T00:00:00Z,false\n' "$i"
            done
            ;;
        *) printf '%s\n' 'name,description,value,comment,expiration,created_at,console_managed' \
               'lnmp-good-actors,d,192.0.2.0/24,"office, hq",never,2026-12-31T00:00:00Z,false' ;;
    esac
    exit 0
fi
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
if [[ "$*" = 'stop crowdsec' && "${FAKE_STOP_FAIL:-0}" = 1 ]]; then exit 1; fi
if [[ "$*" = 'stop crowdsec' ]]; then rm -f "$FAKE_CROWDSEC_ACTIVE"; fi
if [[ "$*" = 'restart crowdsec' ]]; then
    : > "$FAKE_ENGINE_ACTIVE"
    : > "$FAKE_CROWDSEC_ACTIVE"
fi
if [[ "$*" = 'start crowdsec' && "${FAKE_RELOAD_FAIL:-0}" = 1 ]]; then exit 1; fi
if [[ "$*" = 'start crowdsec' && "${FAKE_START_FAIL_ONCE:-0}" = 1 \
        && ! -e "$FAKE_START_FAILURE_USED" ]]; then
    : > "$FAKE_START_FAILURE_USED"
    exit 1
fi
if [[ "$*" = 'start crowdsec' ]]; then : > "$FAKE_CROWDSEC_ACTIVE"; fi
if [[ "$*" = 'is-active --quiet crowdsec' ]]; then [[ -f "$FAKE_CROWDSEC_ACTIVE" ]]; exit; fi
if [[ "$*" = 'enable --now lnmp-crowdsec-rules-update.timer' \
        && "${FAKE_TIMER_ENABLE_FAIL:-0}" = 1 ]]; then exit 1; fi
if [[ "$*" = 'enable --now lnmp-crowdsec-rules-update.timer' ]]; then
    : > "$FAKE_TIMER_ENABLED"
    : > "$FAKE_TIMER_ACTIVE"
fi
if [[ "$*" = 'enable lnmp-crowdsec-rules-update.timer' ]]; then : > "$FAKE_TIMER_ENABLED"; fi
if [[ "$*" = 'start lnmp-crowdsec-rules-update.timer' ]]; then : > "$FAKE_TIMER_ACTIVE"; fi
if [[ "$*" = 'disable --now lnmp-crowdsec-rules-update.timer' ]]; then
    rm -f "$FAKE_TIMER_ENABLED" "$FAKE_TIMER_ACTIVE"
fi
if [[ "$*" = 'is-enabled --quiet lnmp-crowdsec-rules-update.timer' ]]; then
    [[ -f "$FAKE_TIMER_ENABLED" ]]
    exit
fi
if [[ "$*" = 'is-active --quiet lnmp-crowdsec-rules-update.timer' ]]; then
    [[ -f "$FAKE_TIMER_ACTIVE" ]]
    exit
fi
if [[ "$*" = 'is-enabled lnmp-crowdsec-rules-update.timer' ]]; then
    [[ -f "$FAKE_TIMER_ENABLED" ]] && printf 'enabled\n' || { printf 'disabled\n'; exit 1; }
fi
if [[ "$*" = 'is-active lnmp-crowdsec-rules-update.timer' ]]; then
    [[ -f "$FAKE_TIMER_ACTIVE" ]] && printf 'active\n' || { printf 'inactive\n'; exit 3; }
fi
if [[ "$*" = 'show lnmp-crowdsec-rules-update.timer --property=NextElapseUSecRealtime --value' ]]; then
    printf 'Thu 2026-12-10 06:00:00 UTC\n'
fi
if [[ "$*" = 'reload nginx' && "${FAKE_NGINX_RELOAD_FAIL:-0}" = 1 ]]; then exit 1; fi
if [[ "$*" = 'is-active --quiet nginx' && "${FAKE_NGINX_INACTIVE:-0}" = 1 ]]; then exit 3; fi
exit 0
EOF
cat > "$CROWDSEC_NGINX_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$CSCLI_BIN" "$CROWDSEC_BIN" "$CROWDSEC_SYSTEMCTL" "$CROWDSEC_NGINX_BIN"
export FAKE_CSCLI_LOG="${TEST_TMP}/cscli.log"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export FAKE_CROWDSEC_ACTIVE="${TEST_TMP}/crowdsec-active"
export FAKE_START_FAILURE_USED="${TEST_TMP}/start-failure-used"
export FAKE_HUB_UPDATE_COUNT="${TEST_TMP}/hub-update-count"
export FAKE_TIMER_ENABLED="${TEST_TMP}/timer-enabled"
export FAKE_TIMER_ACTIVE="${TEST_TMP}/timer-active"

export FAKE_ENGINE_ACTIVE="${TEST_TMP}/engine-active"
: > "$FAKE_CROWDSEC_ACTIVE"
: > "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed"
: > "${CROWDSEC_CONFIG_DIR}/hub/wordpress-installed"
mkdir -p "$(dirname "$CROWDSEC_ROLE_FILE")"
printf '%s\n' standalone > "$CROWDSEC_ROLE_FILE"
crowdsec_rules_update > "${TEST_TMP}/rules-success.out"
SUCCESS_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/rules-success.out")
assert_eq completed "$(cat "${SUCCESS_BACKUP}/status")" 'successful rules status'
assert_eq changed "$(cat "${CROWDSEC_CONFIG_DIR}/hub/marker")" 'successful rules content'
assert_eq changed "$(cat "${CROWDSEC_DATA_DIR}/marker")" 'successful Hub data content'
[[ ! -e "${CROWDSEC_CONFIG_DIR}/scenarios/marker" ]] \
    || fail 'successful Hub upgrade retained removed scenario'
stop_count=$(grep -Fxc 'stop crowdsec' "$FAKE_SYSTEMCTL_LOG")
backup_count=$(find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d \
    -name '*-crowdsec-rules-*' | wc -l | tr -d ' ')
FAKE_HUB_INDEX_CHANGE=0 crowdsec_rules_update > "${TEST_TMP}/rules-current.out"
assert_eq "$stop_count" "$(grep -Fxc 'stop crowdsec' "$FAKE_SYSTEMCTL_LOG")" \
    'current Hub update service stop count'
assert_eq "$backup_count" "$(find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d \
    -name '*-crowdsec-rules-*' | wc -l | tr -d ' ')" 'current Hub update backup count'
assert_eq current "$(_crowdsec_rules_state_value result)" 'current Hub state result'
grep -Fq 'service was not stopped' "${TEST_TMP}/rules-current.out" \
    || fail 'current Hub update did not report no-service-stop behavior'
rm -f "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed" \
    "${CROWDSEC_CONFIG_DIR}/hub/wordpress-installed"
FAKE_HUB_INDEX_CHANGE=0 crowdsec_rules_update > "${TEST_TMP}/rules-migrate.out"
MIGRATION_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/rules-migrate.out")
assert_eq completed "$(cat "${MIGRATION_BACKUP}/status")" \
    'required collection migration status'
[[ -f "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed" ]] \
    || fail 'scheduled update did not install WordPress AppSec collection'
[[ -f "${CROWDSEC_CONFIG_DIR}/hub/wordpress-installed" ]] \
    || fail 'scheduled update did not install WordPress behavior collection'
grep -Fq 'collections install crowdsecurity/appsec-wordpress' "$FAKE_CSCLI_LOG" \
    || fail 'scheduled update did not dispatch WordPress AppSec installation'
grep -Fq 'collections install crowdsecurity/wordpress' "$FAKE_CSCLI_LOG" \
    || fail 'scheduled update did not dispatch WordPress behavior installation'
if grep -Fq 'collections inspect crowdsecurity/' "$FAKE_CSCLI_LOG"; then
    fail 'scheduled migration relied on inspect, which succeeds for uninstalled collections'
fi
assert_eq updated "$(_crowdsec_rules_state_value result)" \
    'required collection migration state result'

rm -f "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed"
set +e
FAKE_WORDPRESS_COLLECTION_INSTALL_FAIL=1 FAKE_HUB_INDEX_CHANGE=0 crowdsec_rules_update \
    > "${TEST_TMP}/rules-migrate-fail.out" 2> "${TEST_TMP}/rules-migrate-fail.err"
rc=$?
set -e
unset FAKE_WORDPRESS_COLLECTION_INSTALL_FAIL
assert_eq 75 "$rc" 'failed required collection migration code'
[[ ! -e "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed" ]] \
    || fail 'failed required collection migration retained partial content'
MIGRATION_ROLLBACK=$(awk -F 'Backup: ' '/Backup: / {print $2}' \
    "${TEST_TMP}/rules-migrate-fail.err")
assert_eq rolled-back "$(cat "${MIGRATION_ROLLBACK}/status")" \
    'failed required collection migration rollback status'
: > "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed"
stop_count=$(grep -Fxc 'stop crowdsec' "$FAKE_SYSTEMCTL_LOG")
backup_count=$(find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d \
    -name '*-crowdsec-rules-*' | wc -l | tr -d ' ')
index_before=$(cat "${CROWDSEC_CONFIG_DIR}/hub/.index.json")
set +e
FAKE_HUB_UPDATE_FAIL=1 crowdsec_rules_update \
    > "${TEST_TMP}/rules-index-fail.out" 2> "${TEST_TMP}/rules-index-fail.err"
rc=$?
set -e
assert_eq 75 "$rc" 'failed Hub index probe code'
assert_eq "$index_before" "$(cat "${CROWDSEC_CONFIG_DIR}/hub/.index.json")" \
    'failed Hub index probe restoration'
assert_eq "$stop_count" "$(grep -Fxc 'stop crowdsec' "$FAKE_SYSTEMCTL_LOG")" \
    'failed Hub index probe service stop count'
assert_eq failed "$(_crowdsec_rules_state_value result)" 'failed Hub index state result'
assert_eq 600 "$(file_mode "$CROWDSEC_RULES_UPDATE_STATE_FILE")" \
    'CrowdSec rule update state mode'

exec 8> "$CROWDSEC_RULES_UPDATE_LOCK_FILE"
flock -n 8
set +e
crowdsec_rules_update > "${TEST_TMP}/rules-lock.out" 2> "${TEST_TMP}/rules-lock.err"
rc=$?
set -e
flock -u 8
exec 8>&-
assert_eq 75 "$rc" 'concurrent rules update code'
grep -Fq 'already running' "${TEST_TMP}/rules-lock.err" \
    || fail 'concurrent rules update did not report lock contention'

printf '%s\n' stable > "${CROWDSEC_CONFIG_DIR}/hub/marker"
printf '%s\n' stable > "${CROWDSEC_CONFIG_DIR}/scenarios/marker"
printf '%s\n' stable > "${CROWDSEC_DATA_DIR}/marker"
export FAKE_HUB_FAIL=1
set +e
crowdsec_rules_update > "${TEST_TMP}/rules-fail.out" 2> "${TEST_TMP}/rules-fail.err"
rc=$?
set -e
unset FAKE_HUB_FAIL
assert_eq 75 "$rc" 'failed rules update code'
assert_eq stable "$(cat "${CROWDSEC_CONFIG_DIR}/hub/marker")" 'rules rollback content'
assert_eq stable "$(cat "${CROWDSEC_CONFIG_DIR}/scenarios/marker")" \
    'rules rollback scenario content'
assert_eq stable "$(cat "${CROWDSEC_DATA_DIR}/marker")" 'rules rollback data content'
ROLLBACK_STATUS=$(find "$CROWDSEC_BACKUP_ROOT" -type f -name status -exec grep -l '^rolled-back$' {} + | tail -n 1)
[[ -n "$ROLLBACK_STATUS" ]] || fail 'rules rollback status missing'


printf '%s\n' stable > "${CROWDSEC_CONFIG_DIR}/hub/marker"
_crowdsec_run_cscli() {
    case "$*" in
        'hub update') printf '%s\n' signal-index > "${CROWDSEC_CONFIG_DIR}/hub/.index.json" ;;
        'hub upgrade') kill -TERM "$BASHPID" ;;
        'hub list --status installed --full -o raw')
            printf '%s\n' \
                'name,status,version,description,type' \
                'crowdsecurity/syslog-logs,enabled,1.0,,parsers' \
                'crowdsecurity/nginx,enabled,1.0,,collections' \
                'crowdsecurity/appsec-virtual-patching,enabled,1.0,,collections' \
                'crowdsecurity/appsec-generic-rules,enabled,1.0,,collections' \
                'crowdsecurity/appsec-wordpress,enabled,1.0,,collections' \
                'crowdsecurity/wordpress,enabled,1.0,,collections' \
                'crowdsecurity/whitelist-good-actors,enabled,1.0,,collections'
            ;;
        'lapi status') return 0 ;;
    esac
}
set +e
crowdsec_rules_update > "${TEST_TMP}/rules-signal.out" 2> "${TEST_TMP}/rules-signal.err"
rc=$?
set -e
assert_eq 143 "$rc" 'interrupted rules update code'
assert_eq stable "$(cat "${CROWDSEC_CONFIG_DIR}/hub/marker")" 'signal rules rollback content'
SIGNAL_BACKUP=$(awk -F 'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rules-signal.err")
assert_eq rolled-back "$(cat "${SIGNAL_BACKUP}/status")" 'signal rules rollback status'
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/crowdsec.sh"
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

: > "$FAKE_CROWDSEC_ACTIVE"
mkdir -p "$(dirname "$CROWDSEC_SERVICE_FILE")" "$(dirname "$CROWDSEC_ROLE_FILE")"
printf '%s\n' standalone > "$CROWDSEC_ROLE_FILE"
printf '%s\n' '[Service]' 'ProtectHome=true' > "$CROWDSEC_SERVICE_FILE"
rm -f "${CROWDSEC_CONFIG_DIR}/hub/syslog-parser-installed"
crowdsec_repair > "${TEST_TMP}/repair-success.out"
REPAIR_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/repair-success.out")
assert_eq completed "$(cat "${REPAIR_BACKUP}/status")" 'successful repair status'
assert_line 'ProtectHome=tmpfs' "$CROWDSEC_SERVICE_FILE" 'repaired service sandbox'
[[ -f "${CROWDSEC_CONFIG_DIR}/hub/syslog-parser-installed" ]] \
    || fail 'repair did not install the raw log parser'

rm -f "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed"
: > "$FAKE_CSCLI_LOG"
FAKE_HUB_INDEX_CHANGE=0 crowdsec_repair > "${TEST_TMP}/repair-hub-content.out"
[[ -f "${CROWDSEC_CONFIG_DIR}/hub/appsec-wordpress-installed" ]] \
    || fail 'repair did not reconcile required WordPress AppSec content'
grep -Fq 'collections install crowdsecurity/appsec-wordpress' "$FAKE_CSCLI_LOG" \
    || fail 'repair did not dispatch required WordPress AppSec installation'
grep -Fq 'no migration required' "${TEST_TMP}/repair-hub-content.out" \
    || fail 'repair did not continue after the independent Hub reconciliation'

repair_count=$(find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d \
    -name '*-crowdsec-repair-*' | wc -l | tr -d ' ')
crowdsec_repair > "${TEST_TMP}/repair-current.out"
assert_eq "$repair_count" "$(find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d \
    -name '*-crowdsec-repair-*' | wc -l | tr -d ' ')" 'idempotent repair backup count'
grep -Fq 'no migration required' "${TEST_TMP}/repair-current.out" \
    || fail 'idempotent repair did not report current state'

printf '%s\n' '[Service]' 'ProtectHome=true' > "$CROWDSEC_SERVICE_FILE"
rm -f "${CROWDSEC_CONFIG_DIR}/hub/syslog-parser-installed" "$FAKE_START_FAILURE_USED"
export FAKE_START_FAIL_ONCE=1
set +e
crowdsec_repair > "${TEST_TMP}/repair-fail.out" 2> "${TEST_TMP}/repair-fail.err"
rc=$?
set -e
unset FAKE_START_FAIL_ONCE
assert_eq 75 "$rc" 'failed repair code'
assert_line 'ProtectHome=true' "$CROWDSEC_SERVICE_FILE" 'failed repair service rollback'
[[ ! -e "${CROWDSEC_CONFIG_DIR}/hub/syslog-parser-installed" ]] \
    || fail 'failed repair retained parser mutation'
REPAIR_ROLLBACK=$(awk -F 'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/repair-fail.err")
assert_eq rolled-back "$(cat "${REPAIR_ROLLBACK}/status")" 'failed repair rollback status'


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
for role in standalone controller node; do
    printf '%s\n' "$role" > "$CROWDSEC_ROLE_FILE"
    _crowdsec_rules_schedule_preflight \
        || fail "CrowdSec rule schedule rejected supported role: ${role}"
done
printf '%s\n' standalone > "$CROWDSEC_ROLE_FILE"
set +e
FAKE_TIMER_ENABLE_FAIL=1 crowdsec_rules_schedule_enable \
    > "${TEST_TMP}/schedule-enable-fail.out" 2> "${TEST_TMP}/schedule-enable-fail.err"
rc=$?
set -e
assert_eq 75 "$rc" 'failed schedule enable code'
[[ ! -e "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" \
    && ! -e "$CROWDSEC_RULES_UPDATE_TIMER_FILE" ]] \
    || fail 'failed schedule enable retained new units'
printf '%s\n' unmanaged > "$CROWDSEC_RULES_UPDATE_SERVICE_FILE"
set +e
crowdsec_rules_schedule_enable \
    > "${TEST_TMP}/schedule-unmanaged.out" 2> "${TEST_TMP}/schedule-unmanaged.err"
rc=$?
set -e
assert_eq 64 "$rc" 'unmanaged schedule unit rejection code'
assert_line unmanaged "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" \
    'unmanaged schedule unit preservation'
rm -f "$CROWDSEC_RULES_UPDATE_SERVICE_FILE"
expected_state=$(_crowdsec_rules_state_value result)
crowdsec_rules_schedule_enable > "${TEST_TMP}/schedule-enable.out"
assert_line 'OnCalendar=daily' "$CROWDSEC_RULES_UPDATE_TIMER_FILE" 'daily schedule'
assert_line 'RandomizedDelaySec=6h' "$CROWDSEC_RULES_UPDATE_TIMER_FILE" \
    'schedule random delay'
assert_line 'FixedRandomDelay=true' "$CROWDSEC_RULES_UPDATE_TIMER_FILE" \
    'stable host-specific schedule delay'
assert_line 'Persistent=true' "$CROWDSEC_RULES_UPDATE_TIMER_FILE" \
    'persistent schedule'
assert_line 'ExecStart=/usr/bin/lnmp --yes crowdsec rules update' \
    "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" 'schedule command'
[[ -f "$FAKE_TIMER_ENABLED" && -f "$FAKE_TIMER_ACTIVE" ]] \
    || fail 'CrowdSec rule timer was not enabled and started'
crowdsec_rules_schedule_status > "${TEST_TMP}/schedule-status.out"
assert_line 'Timer enabled: enabled' "${TEST_TMP}/schedule-status.out" \
    'enabled schedule status'
assert_line "result: ${expected_state}" "${TEST_TMP}/schedule-status.out" \
    'schedule update state preservation'
crowdsec_rules_schedule_disable > "${TEST_TMP}/schedule-disable.out"
[[ ! -e "$FAKE_TIMER_ENABLED" && ! -e "$FAKE_TIMER_ACTIVE" ]] \
    || fail 'CrowdSec rule timer was not disabled'
crowdsec_rules_schedule_status > "${TEST_TMP}/schedule-disabled-status.out"
assert_line 'Timer enabled: disabled' "${TEST_TMP}/schedule-disabled-status.out" \
    'disabled schedule status'

# Fresh-install rollback must stop CrowdSec before deleting files and report
# failed Nginx restoration rather than claiming cleanup succeeded.
(
    export CROWDSEC_CONFIG_DIR="${TEST_TMP}/remove-stop/config"
    export CROWDSEC_DATA_DIR="${TEST_TMP}/remove-stop/data"
    export CROWDSEC_PLUGIN_DIR="${TEST_TMP}/remove-stop/plugins"
    export CROWDSEC_LUA_DIR="${TEST_TMP}/remove-stop/lua"
    export CROWDSEC_LUA_DATA_DIR="${TEST_TMP}/remove-stop/lua-data"
    export CROWDSEC_BIN="${TEST_TMP}/remove-stop/bin/crowdsec"
    export CSCLI_BIN="${TEST_TMP}/remove-stop/bin/cscli"
    export CROWDSEC_SERVICE_FILE="${TEST_TMP}/remove-stop/crowdsec.service"
    export CROWDSEC_ROLE_FILE="${TEST_TMP}/remove-stop/role"
    export CROWDSEC_ENFORCEMENT_FILE="${TEST_TMP}/remove-stop/enforcement.conf"
    mkdir -p "$CROWDSEC_CONFIG_DIR" "$(dirname "$CROWDSEC_SERVICE_FILE")"
    : > "$CROWDSEC_SERVICE_FILE"
    export FAKE_STOP_FAIL=1
    if _crowdsec_remove_install; then
        fail 'failed CrowdSec stop was ignored during install rollback'
    fi
    [[ -f "$CROWDSEC_SERVICE_FILE" ]] \
        || fail 'install rollback deleted files after CrowdSec stop failure'
)
(
    export CROWDSEC_CONFIG_DIR="${TEST_TMP}/remove-nginx/config"
    export CROWDSEC_DATA_DIR="${TEST_TMP}/remove-nginx/data"
    export CROWDSEC_PLUGIN_DIR="${TEST_TMP}/remove-nginx/plugins"
    export CROWDSEC_LUA_DIR="${TEST_TMP}/remove-nginx/lua"
    export CROWDSEC_LUA_DATA_DIR="${TEST_TMP}/remove-nginx/lua-data"
    export CROWDSEC_BIN="${TEST_TMP}/remove-nginx/bin/crowdsec"
    export CSCLI_BIN="${TEST_TMP}/remove-nginx/bin/cscli"
    export CROWDSEC_SERVICE_FILE="${TEST_TMP}/remove-nginx/crowdsec.service"
    export CROWDSEC_ROLE_FILE="${TEST_TMP}/remove-nginx/role"
    export CROWDSEC_ENFORCEMENT_FILE="${TEST_TMP}/remove-nginx/enforcement.conf"
    mkdir -p "$CROWDSEC_CONFIG_DIR" "$(dirname "$CROWDSEC_SERVICE_FILE")" \
        "$(dirname "$CROWDSEC_ENFORCEMENT_FILE")"
    : > "$CROWDSEC_SERVICE_FILE"
    : > "$CROWDSEC_ENFORCEMENT_FILE"
    export FAKE_NGINX_RELOAD_FAIL=1
    if _crowdsec_remove_install; then
        fail 'failed Nginx reload was ignored during install rollback'
    fi
)


# A locally generated bouncer key requires a running LAPI. Exercise the install
# ordering with archive and filesystem mutations replaced by deterministic fakes.
vhost_security_require_ready() { return 0; }
download_src() {
    if [[ -n "${RACE_MACHINE_SOURCE:-}" && ! -e "${TEST_TMP}/credential-decoy-installed" ]]; then
        printf '%s\n' 'url: https://10.0.0.99:8080' 'login: decoy' 'password: decoy' \
            > "$RACE_MACHINE_SOURCE"
        printf '%s\n' 'zyxwvutsrqponmlkjihgfedcba654321' > "$RACE_KEY_SOURCE"
        : > "${TEST_TMP}/credential-decoy-installed"
    fi
    return 0
}
_crowdsec_install_preflight() { return 0; }
_crowdsec_install_dependencies() { return 0; }
_crowdsec_lua_cjson_dir() { printf '%s\n' "${TEST_TMP}/lua/5.1"; }
# shellcheck disable=SC2329  # Invoked by crowdsec_install in its subshell.
_crowdsec_install_engine_files() {
    printf '%s\n' engine-files >> "${TEST_TMP}/install-order"
    if [[ -n "$4" ]]; then
        printf '%s\n' "$4" > "${TEST_TMP}/last-machine-snapshot"
        cp "$4" "${TEST_TMP}/consumed-machine-credentials"
    fi
}
_crowdsec_install_hub() { printf '%s\n' hub >> "${TEST_TMP}/install-order"; }
_crowdsec_install_bouncer() {
    [[ "$3" = 'abcdefghijklmnopqrstuvwxyz123456' ]] || return 1
    printf '%s\n' bouncer >> "${TEST_TMP}/install-order"
}
record_installed_version() { return 0; }
_crowdsec_verify_bouncer_key() { return 0; }
_crowdsec_reload_nginx() { "$CROWDSEC_SYSTEMCTL" reload nginx; }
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

RACE_MACHINE_SOURCE="${TEST_TMP}/race-machine.yaml"
RACE_KEY_SOURCE="${TEST_TMP}/race-bouncer-key"
printf '%s\n' 'url: https://10.0.0.5:8080/' 'login: original' 'password: original' \
    > "$RACE_MACHINE_SOURCE"
printf '%s\n' 'abcdefghijklmnopqrstuvwxyz123456' > "$RACE_KEY_SOURCE"
chmod 0600 "$RACE_MACHINE_SOURCE" "$RACE_KEY_SOURCE"
crowdsec_install node '' 'https://10.0.0.5:8080' "$RACE_MACHINE_SOURCE" "$RACE_KEY_SOURCE" \
    > "${TEST_TMP}/install-race.out"
assert_line 'url: https://10.0.0.5:8080/' "${TEST_TMP}/consumed-machine-credentials" \
    'machine credential snapshot resisted source replacement'
assert_line 'login: original' "${TEST_TMP}/consumed-machine-credentials" \
    'machine credential snapshot resisted decoy content'
MACHINE_SNAPSHOT=$(cat "${TEST_TMP}/last-machine-snapshot")
[[ ! -e "$MACHINE_SNAPSHOT" ]] || fail 'credential snapshot survived successful install'
unset RACE_MACHINE_SOURCE RACE_KEY_SOURCE

_crowdsec_install_engine_files() {
    [[ -z "$4" ]] || printf '%s\n' "$4" > "${TEST_TMP}/interrupted-machine-snapshot"
    kill -TERM "$BASHPID"
}
_crowdsec_remove_install() {
    : > "${TEST_TMP}/interrupt-cleanup"
}
rm -f "${TEST_TMP}/interrupt-cleanup"
set +e
crowdsec_install node '' 'https://10.0.0.5:8080' \
    "${TEST_TMP}/race-machine.yaml" "${TEST_TMP}/race-bouncer-key" \
    > "${TEST_TMP}/interrupt.out" 2>&1
rc=$?
set -e
assert_eq 143 "$rc" 'interrupted install code'
[[ -f "${TEST_TMP}/interrupt-cleanup" ]] || fail 'interrupted install cleanup missing'
INTERRUPTED_SNAPSHOT=$(cat "${TEST_TMP}/interrupted-machine-snapshot")
[[ ! -e "$INTERRUPTED_SNAPSHOT" ]] || fail 'credential snapshot survived interrupted install'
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
if grep -Fq '_repair_vhost_security_modes' "${REPO_DIR}/tools/crowdsec.sh"; then
    fail 'CrowdSec install still performs implicit vhost migration'
fi
grep -Fq 'vhost_security_require_ready' "${REPO_DIR}/tools/crowdsec.sh" \
    || fail 'CrowdSec install does not require explicit vhost migration'

# --- Central API: off by default, explicit and individually switchable ---
assert_line '      sharing: false' "${TEST_TMP}/render/standalone.yaml" 'default sharing off'
assert_line '        community: false' "${TEST_TMP}/render/standalone.yaml" 'default community pull off'
assert_line '        blocklists: false' "${TEST_TMP}/render/standalone.yaml" 'default blocklist pull off'
_crowdsec_render_console "${TEST_TMP}/render/console.yaml"
for key in share_manual_decisions share_custom share_tainted share_context; do
    assert_line "${key}: false" "${TEST_TMP}/render/console.yaml" "console ${key} default"
done
assert_eq 600 "$(file_mode "${TEST_TMP}/render/console.yaml")" 'console.yaml mode'

CAPI_ORIG_CONFIG="${TEST_TMP}/capi-orig-config.yaml"
cp "${CROWDSEC_CONFIG_DIR}/config.yaml" "$CAPI_ORIG_CONFIG"
cp "${TEST_TMP}/render/standalone.yaml" "${CROWDSEC_CONFIG_DIR}/config.yaml"
_crowdsec_render_console "${CROWDSEC_CONFIG_DIR}/console.yaml"
: > "${CROWDSEC_CONFIG_DIR}/online_api_credentials.yaml"
printf '%s\n' standalone > "$CROWDSEC_ROLE_FILE"
: > "$FAKE_CROWDSEC_ACTIVE"
: > "$FAKE_ENGINE_ACTIVE"
CAPI_CONFIG="${CROWDSEC_CONFIG_DIR}/config.yaml"
CAPI_CREDS="${CROWDSEC_CONFIG_DIR}/online_api_credentials.yaml"

crowdsec_capi_status 0 > "${TEST_TMP}/capi-status-off.out"
assert_line 'Central API registered: no' "${TEST_TMP}/capi-status-off.out" 'unregistered status'
assert_line 'Sharing signals: off' "${TEST_TMP}/capi-status-off.out" 'sharing status off'
crowdsec_status > "${TEST_TMP}/status-capi-off.out"
assert_line 'Central API: not registered' "${TEST_TMP}/status-capi-off.out" 'status reports unregistered'

# Enabling with every switch off is a usage error, not a registration.
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off off off 1 > /dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'all-off enable rejection code'
if grep -Fq 'capi register' "$FAKE_CSCLI_LOG"; then fail 'all-off enable contacted the Central API'; fi

# Nodes never register.
printf '%s\n' node > "$CROWDSEC_ROLE_FILE"
set +e
crowdsec_capi_enable off on off 1 > /dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'node capi rejection code'
printf '%s\n' standalone > "$CROWDSEC_ROLE_FILE"

# --- Edge identity gate: the host cannot know whether a proxy fronts it ---
count_capi_backups_gate() {
    find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d -name '*-crowdsec-capi-*' 2>/dev/null \
        | wc -l | tr -d ' '
}
gate_assert_untouched() {
    local label="$1"
    if grep -Fq 'capi register' "$FAKE_CSCLI_LOG"; then fail "${label}: contacted the Central API"; fi
    [[ ! -s "$CAPI_CREDS" ]] || fail "${label}: wrote credentials"
    cmp -s "$CAPI_CONFIG" "${TEST_TMP}/gate-config.before" || fail "${label}: changed config.yaml"
    assert_eq "$gate_backups_before" "$(count_capi_backups_gate)" "${label}: left a backup"
}
mkdir -p "$(dirname "$CLOUDFLARE_REAL_IP_FILE")"
rm -f "$CLOUDFLARE_REAL_IP_FILE"
cp "$CAPI_CONFIG" "${TEST_TMP}/gate-config.before"
gate_backups_before=$(count_capi_backups_gate)

# 1. No real-IP file and no declaration: refuse before any side effect.
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off > /dev/null 2> "${TEST_TMP}/gate-undeclared.err"
rc=$?
set -e
assert_eq 64 "$rc" 'undeclared edge identity code'
grep -Fq -- '--direct-origin' "${TEST_TMP}/gate-undeclared.err" \
    || fail 'undeclared edge identity gave no remedy'
gate_assert_untouched 'undeclared edge identity'

# 1b. A usage error is deterministic: transient lock contention must not mask it.
exec 8> "$CROWDSEC_RULES_UPDATE_LOCK_FILE"
flock -n 8
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off > /dev/null 2>&1
rc=$?
set -e
flock -u 8
exec 8>&-
assert_eq 64 "$rc" 'edge gate must be evaluated before the configuration lock'
gate_assert_untouched 'undeclared edge identity under lock contention'

# 2. Real-IP file present, unhealthy: refuse with 69, no side effect.
printf '%s\n' 'set_real_ip_from 192.0.2.0/24;' 'real_ip_header X-Forwarded-For;' \
    > "$CLOUDFLARE_REAL_IP_FILE"
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off > /dev/null 2> "${TEST_TMP}/gate-broken.err"
rc=$?
set -e
assert_eq 69 "$rc" 'unhealthy real-IP code'
grep -Fq 'failed inspection' "${TEST_TMP}/gate-broken.err" || fail 'unhealthy real-IP not explained'
gate_assert_untouched 'unhealthy real-IP'

# 2b. Required directives but no trusted range: Nginx would keep the proxy
#     address, so the file must not count as verified.
printf '%s\n' 'real_ip_header CF-Connecting-IP;' 'real_ip_recursive off;' \
    > "$CLOUDFLARE_REAL_IP_FILE"
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off > /dev/null 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'real-IP file without trusted ranges code'
gate_assert_untouched 'real-IP file without trusted ranges'

# 3. Healthy file but nginx stopped: still unhealthy.
printf '%s\n' 'set_real_ip_from 192.0.2.0/24;' 'real_ip_header CF-Connecting-IP;' \
    'real_ip_recursive off;' > "$CLOUDFLARE_REAL_IP_FILE"
: > "$FAKE_CSCLI_LOG"
set +e
FAKE_NGINX_INACTIVE=1 crowdsec_capi_enable off on off > /dev/null 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'inactive nginx real-IP code'
gate_assert_untouched 'inactive nginx'

# 4. Healthy file plus --direct-origin contradict each other.
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off 1 > /dev/null 2> "${TEST_TMP}/gate-contradiction.err"
rc=$?
set -e
assert_eq 64 "$rc" 'contradictory declaration code'
grep -Fq 'contradicts' "${TEST_TMP}/gate-contradiction.err" || fail 'contradiction not explained'
gate_assert_untouched 'contradictory declaration'

# 5. A symlinked real-IP path counts as present and fails inspection.
rm -f "$CLOUDFLARE_REAL_IP_FILE"
ln -s "${TEST_TMP}/does-not-exist" "$CLOUDFLARE_REAL_IP_FILE"
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off 1 > /dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'symlinked real-IP with direct-origin code'
gate_assert_untouched 'symlinked real-IP'
rm -f "$CLOUDFLARE_REAL_IP_FILE"

# 6. disable never needs an edge declaration, and a refused enable must not
#    have leaked state into it.
crowdsec_capi_disable > "${TEST_TMP}/gate-disable.out"
grep -Fq 'already disabled' "${TEST_TMP}/gate-disable.out" || fail 'disable blocked by edge gate'

# 7. Healthy real-IP configuration passes without --direct-origin.
printf '%s\n' 'set_real_ip_from 192.0.2.0/24;' 'real_ip_header CF-Connecting-IP;' \
    'real_ip_recursive off;' > "$CLOUDFLARE_REAL_IP_FILE"
crowdsec_capi_enable off on off > "${TEST_TMP}/gate-cloudflare.out"
grep -Fq 'Cloudflare real-IP verified' "${TEST_TMP}/gate-cloudflare.out" \
    || fail 'verified edge identity not reported'
crowdsec_capi_status 0 > "${TEST_TMP}/gate-status-edge.out"
grep -Fq 'Edge identity: Cloudflare real-IP configured' "${TEST_TMP}/gate-status-edge.out" \
    || fail 'status does not report configured real-IP'

# --- Observability: counts by origin and scope, allowlist content ---
FAKE_DECISIONS_LIST=mixed FAKE_ALLOWLIST=present crowdsec_capi_status 0 \
    > "${TEST_TMP}/obs-mixed.out"
assert_line '  CAPI Ip: 2' "${TEST_TMP}/obs-mixed.out" 'CAPI ip count'
assert_line '  CAPI Range: 1' "${TEST_TMP}/obs-mixed.out" 'CAPI range count'
# 192.0.2.9 is banned by both origins; each must still be counted once.
assert_line '  crowdsec Ip: 1' "${TEST_TMP}/obs-mixed.out" 'local decision survives CAPI duplicate'
assert_line '  192.0.2.0/24' "${TEST_TMP}/obs-mixed.out" 'allowlist value with quoted comment'
FAKE_DECISIONS_LIST=null FAKE_ALLOWLIST=empty crowdsec_capi_status 0 > "${TEST_TMP}/obs-null.out"
assert_line '  none' "${TEST_TMP}/obs-null.out" 'null decision list'
assert_line '  empty' "${TEST_TMP}/obs-null.out" 'empty allowlist'
FAKE_ALLOWLIST=absent crowdsec_capi_status 0 > "${TEST_TMP}/obs-absent.out"
grep -Fq 'not created' "${TEST_TMP}/obs-absent.out" || fail 'absent allowlist not explained'
FAKE_ALLOWLIST=present FAKE_ALLOWLIST_API_FAIL=1 crowdsec_capi_status 0 \
    > "${TEST_TMP}/obs-allow-outage.out"
if grep -Fq 'not created' "${TEST_TMP}/obs-allow-outage.out"; then
    fail 'an allowlist API outage was reported as a missing allowlist'
fi
grep -Fq 'unavailable' "${TEST_TMP}/obs-allow-outage.out" || fail 'allowlist outage not reported'
FAKE_ALLOWLIST=many crowdsec_capi_status 0 > "${TEST_TMP}/obs-many.out"
assert_line '  ... and 5 more' "${TEST_TMP}/obs-many.out" 'allowlist truncation'
assert_eq 20 "$(grep -c '^  192\.0\.2\.[0-9]*$' "${TEST_TMP}/obs-many.out")" 'allowlist shown cap'
set +e
FAKE_DECISIONS_LIST_FAIL=1 crowdsec_capi_status 0 > "${TEST_TMP}/obs-fail.out" 2>&1
rc=$?
set -e
assert_eq 0 "$rc" 'unavailable decisions must not fail status'
grep -Fq 'unavailable' "${TEST_TMP}/obs-fail.out" || fail 'unreachable local API not reported'
grep -Fq -- 'decisions list --all --origin CAPI -o json' "$FAKE_CSCLI_LOG" \
    || fail 'status did not query Central API decisions with --all and --origin'
crowdsec_capi_disable > /dev/null
rm -f "$CLOUDFLARE_REAL_IP_FILE"

# Registration failure leaves every file untouched and no backup behind.
count_capi_backups() {
    find "$CROWDSEC_BACKUP_ROOT" -maxdepth 1 -type d -name '*-crowdsec-capi-*' | wc -l | tr -d ' '
}
cp "$CAPI_CONFIG" "${TEST_TMP}/capi-before.yaml"
capi_backups_before=$(count_capi_backups)
set +e
FAKE_CAPI_REGISTER_FAIL=1 crowdsec_capi_enable off on off 1 > /dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'failed registration code'
cmp -s "$CAPI_CONFIG" "${TEST_TMP}/capi-before.yaml" || fail 'failed registration changed config.yaml'
[[ ! -s "$CAPI_CREDS" ]] || fail 'failed registration wrote credentials'
set +e
FAKE_CAPI_REGISTER_EMPTY=1 crowdsec_capi_enable off on off 1 > /dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'unusable registration code'
[[ ! -s "$CAPI_CREDS" ]] || fail 'unusable registration wrote credentials'
assert_eq "$capi_backups_before" "$(count_capi_backups)" 'pre-mutation failure left a backup'

# A held configuration lock blocks Central API changes and repair alike.
exec 8> "$CROWDSEC_RULES_UPDATE_LOCK_FILE"
flock -n 8
: > "$FAKE_CSCLI_LOG"
set +e
crowdsec_capi_enable off on off 1 > /dev/null 2> "${TEST_TMP}/capi-lock.err"
rc=$?
set -e
assert_eq 75 "$rc" 'capi lock contention code'
grep -Fq 'already running' "${TEST_TMP}/capi-lock.err" || fail 'capi lock contention not reported'
if grep -Fq 'capi register' "$FAKE_CSCLI_LOG"; then fail 'locked capi enable still registered'; fi
printf '%s\n' '[Service]' 'ProtectHome=true' > "$CROWDSEC_SERVICE_FILE"
cp "$CROWDSEC_SERVICE_FILE" "${TEST_TMP}/service-locked.before"
set +e
crowdsec_repair > /dev/null 2> "${TEST_TMP}/repair-lock.err"
rc=$?
set -e
flock -u 8
exec 8>&-
assert_eq 75 "$rc" 'repair lock contention code'
grep -Fq 'already running' "${TEST_TMP}/repair-lock.err" || fail 'repair lock contention not reported'
cmp -s "$CROWDSEC_SERVICE_FILE" "${TEST_TMP}/service-locked.before" \
    || fail 'locked repair modified the service unit'
crowdsec_repair > /dev/null

# Post-registration failure rolls the credentials and settings back.
set +e
FAKE_CAPI_STATUS_FAIL=1 crowdsec_capi_enable on on on 1 \
    > "${TEST_TMP}/capi-rollback.out" 2> "${TEST_TMP}/capi-rollback.err"
rc=$?
set -e
assert_eq 75 "$rc" 'capi rollback code'
cmp -s "$CAPI_CONFIG" "${TEST_TMP}/capi-before.yaml" || fail 'capi rollback left config.yaml changed'
[[ ! -s "$CAPI_CREDS" ]] || fail 'capi rollback retained credentials'
CAPI_ROLLBACK=$(awk -F 'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/capi-rollback.err")
assert_eq rolled-back "$(cat "${CAPI_ROLLBACK}/status")" 'capi rollback status'
assert_eq 700 "$(file_mode "$CAPI_ROLLBACK")" 'capi backup directory mode'

# Pull-only: community on, sharing off, console lists off.
crowdsec_capi_enable off on off 1 > "${TEST_TMP}/capi-pull.out"
assert_line '      sharing: false' "$CAPI_CONFIG" 'pull-only sharing stays off'
assert_line '        community: true' "$CAPI_CONFIG" 'pull-only community on'
assert_line '        blocklists: false' "$CAPI_CONFIG" 'pull-only blocklists off'
assert_line 'login: fake-machine' "$CAPI_CREDS" 'credentials installed'
assert_eq 600 "$(file_mode "$CAPI_CREDS")" 'credentials mode'
assert_eq 1 "$(grep -c '^      pull:$' "$CAPI_CONFIG")" 'single pull block'
grep -Fq 'Without sharing' "${TEST_TMP}/capi-pull.out" || fail 'Lite-list notice missing'
for key in share_custom share_tainted; do
    assert_line "${key}: false" "${CROWDSEC_CONFIG_DIR}/console.yaml" "console ${key} after enable"
done
crowdsec_capi_status 0 > "${TEST_TMP}/capi-status-pull.out"
assert_line 'Central API registered: yes' "${TEST_TMP}/capi-status-pull.out" 'registered status'
assert_line 'Pull community blocklist: on' "${TEST_TMP}/capi-status-pull.out" 'pull status'
assert_line 'Sharing signals: off' "${TEST_TMP}/capi-status-pull.out" 'pull-only sharing status'

# Re-enable with sharing: reuses credentials, never registers a second machine.
: > "$FAKE_CSCLI_LOG"
crowdsec_capi_enable on on off 1 > "${TEST_TMP}/capi-share.out"
if grep -Fq 'capi register' "$FAKE_CSCLI_LOG"; then fail 'second enable registered another machine'; fi
assert_line '      sharing: true' "$CAPI_CONFIG" 'sharing enabled'
grep -Fq 'Sharing sends' "${TEST_TMP}/capi-share.out" || fail 'sharing disclosure missing'
if grep -Fq 'decisions delete --origin CAPI' "$FAKE_CSCLI_LOG"; then
    fail 'enable purged community decisions while community pull stays on'
fi

# Turning pulls off removes only the origins no longer pulled.
: > "$FAKE_CSCLI_LOG"
crowdsec_capi_enable on off off 1 > /dev/null
grep -Fq 'decisions delete --origin CAPI' "$FAKE_CSCLI_LOG" || fail 'community decisions not purged'
grep -Fq 'decisions delete --origin lists' "$FAKE_CSCLI_LOG" || fail 'list decisions not purged'
assert_line '        community: false' "$CAPI_CONFIG" 'community pull disabled'

# A failed purge is reported but settings stay applied.
set +e
FAKE_DECISIONS_DELETE_FAIL=1 crowdsec_capi_enable on off off 1 > /dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'failed decision purge code'
assert_line '        community: false' "$CAPI_CONFIG" 'purge failure keeps settings'

# Disable empties credentials, turns everything off, is idempotent.
crowdsec_capi_disable > "${TEST_TMP}/capi-disable.out"
[[ ! -s "$CAPI_CREDS" ]] || fail 'disable retained credentials'
assert_line '      sharing: false' "$CAPI_CONFIG" 'disable sharing off'
assert_line '        blocklists: false' "$CAPI_CONFIG" 'disable blocklists off'
: > "$FAKE_CSCLI_LOG"
capi_backups_before=$(count_capi_backups)
crowdsec_capi_disable > "${TEST_TMP}/capi-disable-again.out"
grep -Fq 'already disabled' "${TEST_TMP}/capi-disable-again.out" || fail 'disable not idempotent'
assert_eq "$capi_backups_before" "$(count_capi_backups)" 'idempotent disable created a backup'
if grep -Fq 'capi register' "$FAKE_CSCLI_LOG"; then fail 'idempotent disable contacted the Central API'; fi

# A purge that fails after disable committed is repaired by rerunning disable,
# even though the host already reads as disabled.
crowdsec_capi_enable on on on 1 > /dev/null
set +e
FAKE_DECISIONS_DELETE_FAIL=1 crowdsec_capi_disable > /dev/null 2> "${TEST_TMP}/capi-disable-purge.err"
rc=$?
set -e
assert_eq 75 "$rc" 'failed disable purge code'
[[ ! -s "$CAPI_CREDS" ]] || fail 'failed disable purge retained credentials'
grep -Fq 'rerun' "${TEST_TMP}/capi-disable-purge.err" || fail 'failed disable purge gave no retry hint'
: > "$FAKE_CSCLI_LOG"
crowdsec_capi_disable > "${TEST_TMP}/capi-disable-retry.out"
grep -Fq 'decisions delete --origin CAPI' "$FAKE_CSCLI_LOG" \
    || fail 'disable retry did not purge community decisions'
grep -Fq 'decisions delete --origin lists' "$FAKE_CSCLI_LOG" \
    || fail 'disable retry did not purge list decisions'

# Hosts installed before explicit settings existed: keys absent, upstream
# defaults (on) would apply once registered, so status must say so, and enable
# must write explicit values without duplicating the block.
awk '!/^      pull:$/ && !/^        (community|blocklists):/ && !/^      sharing:/' \
    "$CAPI_CONFIG" > "${TEST_TMP}/legacy.yaml"
cp "${TEST_TMP}/legacy.yaml" "$CAPI_CONFIG"
crowdsec_capi_status 0 > "${TEST_TMP}/capi-status-legacy.out"
assert_line 'Sharing signals: default(on)' "${TEST_TMP}/capi-status-legacy.out" 'legacy sharing default'
crowdsec_capi_enable off on off 1 > /dev/null
assert_line '      sharing: false' "$CAPI_CONFIG" 'legacy enable sharing explicit'
assert_line '        community: true' "$CAPI_CONFIG" 'legacy enable community explicit'
assert_eq 1 "$(grep -c '^    online_client:$' "$CAPI_CONFIG")" 'legacy enable single online_client'
crowdsec_capi_disable > /dev/null

# repair and rules update must preserve a registered, non-default configuration
# byte for byte and never contact the Central API, even when they roll back.
crowdsec_capi_enable on off on 1 > /dev/null
CAPI_CONSOLE="${CROWDSEC_CONFIG_DIR}/console.yaml"
for file in config.yaml console.yaml online_api_credentials.yaml; do
    cp "${CROWDSEC_CONFIG_DIR}/${file}" "${TEST_TMP}/preserve.${file}"
done
: > "$FAKE_CSCLI_LOG"
crowdsec_rules_update > /dev/null
printf '%s\n' '[Service]' 'ProtectHome=true' > "$CROWDSEC_SERVICE_FILE"
crowdsec_repair > /dev/null
set +e
FAKE_HUB_FAIL=1 crowdsec_rules_update > /dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'rolled-back rules update code'
if grep -Fq 'capi ' "$FAKE_CSCLI_LOG"; then fail 'repair or rules update touched the Central API'; fi
for file in config.yaml console.yaml online_api_credentials.yaml; do
    cmp -s "${CROWDSEC_CONFIG_DIR}/${file}" "${TEST_TMP}/preserve.${file}" \
        || fail "repair or rules update changed ${file}"
done
[[ -s "$CAPI_CREDS" && -f "$CAPI_CONSOLE" ]] || fail 'registered state was lost'
crowdsec_capi_disable > /dev/null

# An unprivileged reader must not be told "not registered" about credentials it
# cannot open. Root reads everything, so this only runs in non-root CI jobs.
if [[ $(id -u) -ne 0 ]]; then
    crowdsec_capi_enable off on off 1 > /dev/null
    chmod 000 "$CAPI_CREDS"
    assert_eq unknown "$(_crowdsec_capi_registration_state)" 'unreadable credentials state'
    crowdsec_capi_status 0 > "${TEST_TMP}/capi-status-unreadable.out"
    grep -Fq 'Active decisions by origin:' "${TEST_TMP}/capi-status-unreadable.out" \
        || fail 'unreadable credentials hid the observability summary'
    grep -Fq 'Operator allowlist' "${TEST_TMP}/capi-status-unreadable.out" \
        || fail 'unreadable credentials hid the allowlist summary'
    set +e
    crowdsec_capi_status 1 > /dev/null 2>&1
    rc=$?
    set -e
    assert_eq 69 "$rc" 'unreadable remote status code'
    chmod 600 "$CAPI_CREDS"
    crowdsec_capi_disable > /dev/null
fi

# CLI surface: invalid switch values fail before any root check or mutation.
set +e
env LNMP_ASSUME_YES=1 bash "${REPO_DIR}/tools/crowdsec.sh" capi enable --sharing maybe \
    > "${TEST_TMP}/cli-capi-bad.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'CLI invalid capi value code'
set +e
env LNMP_ASSUME_YES=1 bash "${REPO_DIR}/tools/crowdsec.sh" capi bogus \
    > "${TEST_TMP}/cli-capi-bogus.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'CLI unknown capi subcommand code'
cp "$CAPI_ORIG_CONFIG" "$CAPI_CONFIG"

echo 'crowdsec core behavior tests passed'
