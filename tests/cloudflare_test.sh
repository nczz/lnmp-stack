#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" = "$2" ]] || fail "$3: expected '$1', got '$2'"; }
assert_line() { grep -Fqx -- "$1" "$2" || fail "$3: missing '$1'"; }

export LNMP_NGINX_CONF_DIR="${TEST_TMP}/nginx"
export VHOST_SECURITY_DIR="${LNMP_NGINX_CONF_DIR}/security/vhost_modes.d"
export LNMP_BACKUP_ROOT="${TEST_TMP}/backups"
export CLOUDFLARE_BACKUP_ROOT="$LNMP_BACKUP_ROOT"
export LNMP_VERSION_STATE="${TEST_TMP}/installed-versions"
export CLOUDFLARE_REAL_IP_FILE="${LNMP_NGINX_CONF_DIR}/security/edge.d/cloudflare-real-ip.conf"
export CLOUDFLARE_NGINX_BIN="${TEST_TMP}/bin/nginx"
export CLOUDFLARE_SYSTEMCTL="${TEST_TMP}/bin/systemctl"
export CLOUDFLARE_CURL_BIN="${TEST_TMP}/bin/curl"
export CLOUDFLARE_IPS_V4_URL='https://fixtures.invalid/ips-v4'
export CLOUDFLARE_AOP_DIR="${TEST_TMP}/etc/cloudflare/aop"
export CLOUDFLARE_VHOST_DIR="${LNMP_NGINX_CONF_DIR}/vhost"
export CLOUDFLARE_EDGE_SYNC_BIN="${TEST_TMP}/edge/bin/worker-bouncer"
export CLOUDFLARE_EDGE_SYNC_CONFIG="${TEST_TMP}/edge/etc/worker.yaml"
export CLOUDFLARE_EDGE_SYNC_SERVICE="${TEST_TMP}/edge/systemd/worker.service"
export CLOUDFLARE_EDGE_SYNC_STATE="${TEST_TMP}/edge/state"
export CLOUDFLARE_IPS_V6_URL='https://fixtures.invalid/ips-v6'
export FAKE_V4="${TEST_TMP}/ips-v4"
export FAKE_V6="${TEST_TMP}/ips-v6"
export FAKE_NGINX_FAIL_ONCE="${TEST_TMP}/nginx-fail-once"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export CLOUDFLARE_PROXY_STATE_DIR="${TEST_TMP}/proxy-state"
export CLOUDFLARE_PROXY_RULES_FILE="${TEST_TMP}/proxy/cloudflare-proxy.nft"
export CLOUDFLARE_PROXY_SERVICE="${TEST_TMP}/proxy/lnmp-cloudflare-proxy.service"
export CLOUDFLARE_PROXY_LIVE_SNAPSHOT="${CLOUDFLARE_PROXY_STATE_DIR}/live.rules"
export CLOUDFLARE_NFT_BIN="${TEST_TMP}/bin/nft"
export FAKE_NFT_ACTIVE="${TEST_TMP}/nft-active"
export FAKE_NFT_RULESET="${TEST_TMP}/nft-ruleset"
export FAKE_NFT_FAIL_ONCE="${TEST_TMP}/nft-fail-once"
export CLOUDFLARE_JOURNALCTL_BIN="${TEST_TMP}/bin/journalctl"
export FAKE_NGINX_EXTRA_CONF="${TEST_TMP}/nginx-extra.conf"
export FAKE_SYSTEMCTL_FAIL_ONCE="${TEST_TMP}/systemctl-fail-once"
export FAKE_SYSTEMCTL_SIGNAL_ONCE="${TEST_TMP}/systemctl-signal-once"
export FAKE_JOURNAL_NOT_READY="${TEST_TMP}/journal-not-ready"
export FAKE_EDGE_BINARY_TEST_FAIL="${TEST_TMP}/edge-test-fail"
export FAKE_EDGE_BINARY_LOG="${TEST_TMP}/edge-binary.log"
export FAKE_EDGE_DELETE_FAIL="${TEST_TMP}/edge-delete-fail"

# shellcheck source=/dev/null
source "${REPO_DIR}/versions.conf"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/vhost_security.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/cloudflare.sh"

mkdir -p "${TEST_TMP}/bin" "$VHOST_SECURITY_DIR" \
    "${LNMP_NGINX_CONF_DIR}/security/enforcement.d" \
    "${LNMP_NGINX_CONF_DIR}/security/edge.d"
printf '%s\n' 'http {' '    include security/vhost_security.conf;' '}' \
    > "${LNMP_NGINX_CONF_DIR}/nginx.conf"
cat > "${LNMP_NGINX_CONF_DIR}/security/vhost_security.conf" <<'EOF'
map $host $lnmp_security_mode {
    hostnames;
    default managed;
    include security/vhost_modes.d/*.conf;
}
include security/enforcement.d/*.conf;
include security/edge.d/*.conf;
EOF
cat > "$CLOUDFLARE_NGINX_BIN" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" = '-t' && -f "$FAKE_NGINX_FAIL_ONCE" ]]; then
    remaining=$(cat "$FAKE_NGINX_FAIL_ONCE")
    if (( remaining > 0 )); then
        printf '%s\n' "$((remaining - 1))" > "$FAKE_NGINX_FAIL_ONCE"
        exit 0
    fi
    rm -f "$FAKE_NGINX_FAIL_ONCE"
    exit 1
fi
if [[ "$*" = '-T' ]]; then
    [[ ! -f "$FAKE_NGINX_EXTRA_CONF" ]] || cat "$FAKE_NGINX_EXTRA_CONF"
    shopt -s nullglob
    for file in "$CLOUDFLARE_VHOST_DIR"/*.conf; do cat "$file"; done
fi
exit 0
EOF
cat > "$CLOUDFLARE_SYSTEMCTL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SYSTEMCTL_LOG"
if [[ "${1:-}" = show ]]; then
    printf '%s\n' '0123456789abcdef0123456789abcdef'
    exit 0
fi
if [[ -f "$FAKE_SYSTEMCTL_FAIL_ONCE" \
    && "$*" = "$(cat "$FAKE_SYSTEMCTL_FAIL_ONCE")" ]]; then
    rm -f "$FAKE_SYSTEMCTL_FAIL_ONCE"
    exit 1
fi
if [[ -f "$FAKE_SYSTEMCTL_SIGNAL_ONCE" ]]; then
    IFS=$'\t' read -r signal_name signal_command < "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
    if [[ "$*" = "$signal_command" ]]; then
        rm -f "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
        kill "-${signal_name}" "$PPID"
        /bin/sleep 0.05
    fi
fi
exit 0
EOF
cat > "$CLOUDFLARE_JOURNALCTL_BIN" <<'EOF'
#!/usr/bin/env bash
if [[ ! -f "$FAKE_JOURNAL_NOT_READY" ]]; then
    printf '%s\n' 'Successfully deployed infra for all accounts'
fi
exit 0
EOF
cat > "$CLOUDFLARE_CURL_BIN" <<'EOF'
#!/usr/bin/env bash
output=''
url=''
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) output="$2"; shift 2 ;;
        http*) url="$1"; shift ;;
        *) shift ;;
    esac
done
case "$url" in
    *ips-v4) cp "$FAKE_V4" "$output" ;;
    *ips-v6) cp "$FAKE_V6" "$output" ;;
    *) exit 22 ;;
esac
EOF
cat > "$CLOUDFLARE_NFT_BIN" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -f)
        if [[ -f "$FAKE_NFT_FAIL_ONCE" ]]; then
            rm -f "$FAKE_NFT_FAIL_ONCE"
            exit 1
        fi
        sed '/^delete table inet lnmp_cloudflare_proxy$/d' "$2" > "$FAKE_NFT_RULESET"
        : > "$FAKE_NFT_ACTIVE"
        ;;
    list)
        [[ -f "$FAKE_NFT_ACTIVE" ]] || exit 1
        cat "$FAKE_NFT_RULESET"
        ;;
    delete)
        rm -f "$FAKE_NFT_ACTIVE" "$FAKE_NFT_RULESET"
        ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$CLOUDFLARE_NGINX_BIN" "$CLOUDFLARE_SYSTEMCTL" \
    "$CLOUDFLARE_CURL_BIN" "$CLOUDFLARE_NFT_BIN" "$CLOUDFLARE_JOURNALCTL_BIN"

cat > "$FAKE_V4" <<'EOF'
173.245.48.0/20
103.21.244.0/22
103.22.200.0/22
103.31.4.0/22
141.101.64.0/18
108.162.192.0/18
190.93.240.0/20
188.114.96.0/20
197.234.240.0/22
198.41.128.0/17
162.158.0.0/15
104.16.0.0/13
104.24.0.0/14
172.64.0.0/13
131.0.72.0/22
EOF
cat > "$FAKE_V6" <<'EOF'
2400:cb00::/32
2606:4700::/32
2803:f800::/32
2405:b500::/32
2405:8100::/32
2a06:98c0::/29
2c0f:f248::/32
EOF
cp "$FAKE_V4" "${TEST_TMP}/base-v4"
cp "$FAKE_V6" "${TEST_TMP}/base-v6"

cloudflare_real_ip_update > "${TEST_TMP}/update.out"
assert_eq 22 "$(grep -c '^set_real_ip_from ' "$CLOUDFLARE_REAL_IP_FILE")" 'trusted range count'
assert_line 'real_ip_header CF-Connecting-IP;' "$CLOUDFLARE_REAL_IP_FILE" 'real IP header'
assert_line 'real_ip_recursive off;' "$CLOUDFLARE_REAL_IP_FILE" 'single trusted hop'
cp "$CLOUDFLARE_REAL_IP_FILE" "${TEST_TMP}/known-good.conf"
cloudflare_real_ip_inspect

printf '%s\n' '8.8.8.0/24' >> "$FAKE_V4"
printf '1\n' > "$FAKE_NGINX_FAIL_ONCE"
set +e
cloudflare_real_ip_update > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"
rc=$?
set -e
assert_eq 75 "$rc" 'failed Nginx update code'
cmp -s "${TEST_TMP}/known-good.conf" "$CLOUDFLARE_REAL_IP_FILE" \
    || fail 'real-IP rollback did not restore known-good config'
rollback_found=0
while IFS= read -r status_file; do
    [[ "$(cat "$status_file")" = rolled-back ]] && rollback_found=1
done < <(find "$CLOUDFLARE_BACKUP_ROOT" -name status -type f)
assert_eq 1 "$rollback_found" 'real-IP rollback status'

cp "${TEST_TMP}/base-v4" "$FAKE_V4"
cp "${TEST_TMP}/base-v6" "$FAKE_V6"
printf '%s\n' '8.8.8.0/24' >> "$FAKE_V4"
printf 'TERM\treload nginx\n' > "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
set +e
bash -c '
    source "$1/versions.conf"
    source "$1/lib/common.sh"
    source "$1/lib/vhost_security.sh"
    source "$1/lib/cloudflare.sh"
    cloudflare_real_ip_update
' _ "$REPO_DIR" > "${TEST_TMP}/signal-real-ip.out" 2>&1
rc=$?
set -e
assert_eq 143 "$rc" 'terminated real-IP update code'
cmp -s "${TEST_TMP}/known-good.conf" "$CLOUDFLARE_REAL_IP_FILE" \
    || fail 'terminated real-IP update did not roll back'

printf '%s\n' '0.0.0.0/0' > "$FAKE_V4"
set +e
cloudflare_real_ip_update > "${TEST_TMP}/invalid.out" 2> "${TEST_TMP}/invalid.err"
rc=$?
set -e
assert_eq 75 "$rc" 'invalid Cloudflare list code'
cmp -s "${TEST_TMP}/known-good.conf" "$CLOUDFLARE_REAL_IP_FILE" \
    || fail 'invalid list changed active config'

rm -f "$CLOUDFLARE_REAL_IP_FILE"
assert_eq 'Cloudflare real-IP: disabled' "$(cloudflare_real_ip_status)" 'Cloudflare-free status'
vhost_security_is_ready || fail 'empty edge directory must remain valid'

mkdir -p "$CLOUDFLARE_VHOST_DIR"
cat > "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" <<'EOF'
server {
    listen 80;
    server_name edge.example.com;
}
server {
    listen 443 ssl;
    server_name edge.example.com;
    ssl_certificate /cert.pem;
}
server {
    listen 443 ssl;
    server_name direct.example.com;
    ssl_certificate /direct-cert.pem;
}
EOF
cp "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" "${TEST_TMP}/aop-original.conf"
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 365 \
    -subj '/CN=LNMP AOP Test CA' -addext 'basicConstraints=critical,CA:TRUE' \
    -keyout "${TEST_TMP}/aop-ca.key" -out "${TEST_TMP}/aop-ca.pem" >/dev/null 2>&1

printf '1\n' > "$FAKE_NGINX_FAIL_ONCE"
set +e
cloudflare_aop_set enable edge.example.com "${TEST_TMP}/aop-ca.pem" \
    > "${TEST_TMP}/aop-rollback.out" 2> "${TEST_TMP}/aop-rollback.err"
rc=$?
set -e
assert_eq 75 "$rc" 'AOP failed Nginx update code'
cmp -s "${TEST_TMP}/aop-original.conf" "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" \
    || fail 'AOP rollback did not restore vhost'
[[ ! -e "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'AOP rollback left CA installed'

printf 'INT\treload nginx\n' > "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
set +e
bash -c '
    source "$1/versions.conf"
    source "$1/lib/common.sh"
    source "$1/lib/vhost_security.sh"
    source "$1/lib/cloudflare.sh"
    cloudflare_aop_set enable edge.example.com "$2"
' _ "$REPO_DIR" "${TEST_TMP}/aop-ca.pem" > "${TEST_TMP}/aop-signal.out" 2>&1
rc=$?
set -e
assert_eq 130 "$rc" 'interrupted AOP update code'
cmp -s "${TEST_TMP}/aop-original.conf" "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" \
    || fail 'interrupted AOP update did not restore vhost'
[[ ! -e "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'interrupted AOP update left CA installed'

cloudflare_aop_set enable edge.example.com "${TEST_TMP}/aop-ca.pem" \
    > "${TEST_TMP}/aop-enable.out"
assert_eq 1 "$(grep -Fc '# BEGIN LNMP CLOUDFLARE AOP' \
    "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf")" 'per-vhost AOP marker count'
assert_line '    ssl_verify_client on;' \
    "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" 'AOP client verification'
[[ -f "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] || fail 'AOP CA missing'
cloudflare_aop_set disable edge.example.com > "${TEST_TMP}/aop-disable.out"
cmp -s "${TEST_TMP}/aop-original.conf" "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" \
    || fail 'AOP disable did not restore vhost content'
[[ ! -e "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'AOP disable left CA installed'

EDGE_CONFIG="${TEST_TMP}/edge-source.yaml"
cat > "$EDGE_CONFIG" <<'EOF'
crowdsec_config:
  lapi_key: local-bouncer-key-value
  lapi_url: http://127.0.0.1:8080
  insecure_skip_verify: false
cloudflare_config:
  accounts:
    - id: account-id
      zones:
        - zone_id: zone-id
          actions: [ban]
          default_action: ban
      token: cloudflare-api-token
      account_name: operator@example.com
EOF
chmod 0600 "$EDGE_CONFIG"
cloudflare_edge_sync_validate_config "$EDGE_CONFIG"
cp "$EDGE_CONFIG" "${TEST_TMP}/edge-invalid.yaml"
printf '%s\n' '  insecure_skip_verify: true' >> "${TEST_TMP}/edge-invalid.yaml"
chmod 0600 "${TEST_TMP}/edge-invalid.yaml"
set +e
cloudflare_edge_sync_validate_config "${TEST_TMP}/edge-invalid.yaml" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'weak edge-sync TLS config code'
cp "$EDGE_CONFIG" "${TEST_TMP}/edge-env.yaml"
printf '  token: $%s\n' 'CF_TOKEN' >> "${TEST_TMP}/edge-env.yaml"
chmod 0600 "${TEST_TMP}/edge-env.yaml"
set +e
cloudflare_edge_sync_validate_config "${TEST_TMP}/edge-env.yaml" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'edge-sync environment substitution code'
cp "$EDGE_CONFIG" "${TEST_TMP}/edge-log-invalid.yaml"
printf '%s\n' 'log_level: error' >> "${TEST_TMP}/edge-log-invalid.yaml"
chmod 0600 "${TEST_TMP}/edge-log-invalid.yaml"
set +e
cloudflare_edge_sync_validate_config "${TEST_TMP}/edge-log-invalid.yaml" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'edge-sync hidden readiness logging refusal'
cat > "${TEST_TMP}/edge-decoy.yaml" <<'EOF'
decoy:
  lapi_url: https://safe.invalid
  log_level: info
crowdsec_config:
  lapi_key: local-bouncer-key-value
  lapi_url: http://8.8.8.8:8080
cloudflare_config:
  accounts:
    - id: account-id
      zones:
        - zone_id: zone-id
      token: cloudflare-api-token
log_level: error
EOF
chmod 0600 "${TEST_TMP}/edge-decoy.yaml"
set +e
cloudflare_edge_sync_validate_config "${TEST_TMP}/edge-decoy.yaml" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'edge-sync decoy YAML field refusal'
cp "$EDGE_CONFIG" "${TEST_TMP}/edge-duplicate.yaml"
printf '%s\n' 'log_level: info' 'log_level: error' >> "${TEST_TMP}/edge-duplicate.yaml"
chmod 0600 "${TEST_TMP}/edge-duplicate.yaml"
set +e
cloudflare_edge_sync_validate_config "${TEST_TMP}/edge-duplicate.yaml" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'edge-sync duplicate YAML field refusal'



cp "${TEST_TMP}/known-good.conf" "$CLOUDFLARE_REAL_IP_FILE"
download_src() { return 0; }
record_installed_version() { return 0; }
sleep() { return 0; }
tar() {
    local destination="$4" binary
    mkdir -p "${destination}/crowdsec-cloudflare-worker-bouncer-v${CROWDSEC_CLOUDFLARE_WORKER_VER}"
    binary="${destination}/crowdsec-cloudflare-worker-bouncer-v${CROWDSEC_CLOUDFLARE_WORKER_VER}/crowdsec-cloudflare-worker-bouncer"
    cat > "$binary" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_EDGE_BINARY_LOG"
if [[ "$*" == *'-t'* && -f "$FAKE_EDGE_BINARY_TEST_FAIL" ]]; then
    exit 1
fi
if [[ "$*" == *'-d'* && -f "$FAKE_EDGE_DELETE_FAIL" ]]; then
    exit 1
fi
exit 0
EOF
    chmod +x "$binary"
}
mkdir -p "$(dirname "$CLOUDFLARE_EDGE_SYNC_CONFIG")"
: > "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local"
set +e
cloudflare_edge_sync_install "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'edge-sync local overlay refusal'
rm -f "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local"
printf '%s\n' "CROWDSEC_CLOUDFLARE_WORKER=${CROWDSEC_CLOUDFLARE_WORKER_VER}" \
    > "$LNMP_VERSION_STATE"
set +e
cloudflare_edge_sync_install "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'edge-sync existing version state refusal'
rm -f "$LNMP_VERSION_STATE"

: > "$FAKE_EDGE_BINARY_TEST_FAIL"
set +e
cloudflare_edge_sync_install "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'edge-sync upstream validation failure'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_BIN" ]] || fail 'validation failure left edge binary'
rm -f "$FAKE_EDGE_BINARY_TEST_FAIL"

: > "$FAKE_EDGE_BINARY_LOG"
printf '%s\n' 'restart crowdsec-cloudflare-worker-bouncer' > "$FAKE_SYSTEMCTL_FAIL_ONCE"
set +e
cloudflare_edge_sync_install "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'edge-sync restart failure'
grep -Fq -- '-d -c' "$FAKE_EDGE_BINARY_LOG" \
    || fail 'restart failure did not remove remote Worker resources'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_BIN" ]] || fail 'restart failure left edge binary'
EDGE_TEST_FUNCTIONS="$(declare -f download_src record_installed_version sleep tar)"
export EDGE_TEST_FUNCTIONS
: > "$FAKE_EDGE_BINARY_LOG"
printf 'TERM\trestart crowdsec-cloudflare-worker-bouncer\n' > "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
set +e
bash -c '
    source "$1/versions.conf"
    source "$1/lib/common.sh"
    source "$1/lib/vhost_security.sh"
    source "$1/lib/cloudflare.sh"
    eval "$EDGE_TEST_FUNCTIONS"
    cloudflare_edge_sync_install "$2"
' _ "$REPO_DIR" "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
unset EDGE_TEST_FUNCTIONS
assert_eq 143 "$rc" 'edge-sync interrupted startup code'
grep -Fq -- '-d -c' "$FAKE_EDGE_BINARY_LOG" \
    || fail 'interrupted edge-sync startup did not remove remote resources'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_BIN" ]] || fail 'interrupted edge-sync startup left binary'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_CONFIG" ]] || fail 'interrupted edge-sync startup left config'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_SERVICE" ]] || fail 'interrupted edge-sync startup left service'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_STATE" ]] || fail 'interrupted edge-sync startup left state'



: > "$FAKE_EDGE_BINARY_LOG"
: > "$FAKE_JOURNAL_NOT_READY"
set +e
cloudflare_edge_sync_install "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'edge-sync delayed initialization failure'
grep -Fq -- '-d -c' "$FAKE_EDGE_BINARY_LOG" \
    || fail 'delayed initialization did not remove remote Worker resources'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_BIN" ]] || fail 'failed edge-sync install left binary'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_CONFIG" ]] || fail 'failed edge-sync install left config'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_SERVICE" ]] || fail 'failed edge-sync install left service'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_STATE" ]] || fail 'failed edge-sync install left state'
rm -f "$FAKE_JOURNAL_NOT_READY"

: > "$FAKE_JOURNAL_NOT_READY"
: > "$FAKE_EDGE_DELETE_FAIL"
set +e
cloudflare_edge_sync_install "$EDGE_CONFIG" >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'edge-sync remote cleanup failure'
[[ -x "$CLOUDFLARE_EDGE_SYNC_BIN" ]] || fail 'cleanup failure did not retain recovery binary'
[[ -f "$CLOUDFLARE_EDGE_SYNC_CONFIG" ]] || fail 'cleanup failure did not retain recovery config'
cleanup_evidence=0
while IFS= read -r status_file; do
    [[ "$(cat "$status_file")" = remote-cleanup-failed ]] && cleanup_evidence=1
done < <(find "$CLOUDFLARE_BACKUP_ROOT" -name status -type f)
assert_eq 1 "$cleanup_evidence" 'edge-sync remote cleanup evidence'
rm -f "$FAKE_JOURNAL_NOT_READY" "$FAKE_EDGE_DELETE_FAIL"
_cloudflare_edge_sync_remote_cleanup
_cloudflare_edge_sync_remove

cloudflare_edge_sync_install "$EDGE_CONFIG" > "${TEST_TMP}/edge-install.out"
[[ -x "$CLOUDFLARE_EDGE_SYNC_BIN" ]] || fail 'edge-sync binary missing'
[[ -f "$CLOUDFLARE_EDGE_SYNC_SERVICE" ]] || fail 'edge-sync service missing'
if [[ "$(uname -s)" = Darwin ]]; then
    EDGE_MODE=$(stat -f '%Lp' "$CLOUDFLARE_EDGE_SYNC_CONFIG")
else
    EDGE_MODE=$(stat -c '%a' "$CLOUDFLARE_EDGE_SYNC_CONFIG")
fi
assert_eq 600 "$EDGE_MODE" 'edge-sync config mode'
cloudflare_edge_sync_inspect

cp "${TEST_TMP}/known-good.conf" "$CLOUDFLARE_REAL_IP_FILE"
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'proxy-only wildcard listener refusal'
cat > "$FAKE_NGINX_EXTRA_CONF" <<'EOF'
server {
    listen origin.example.com:443 ssl;
    server_name hostname-listener.example.com;
}
EOF
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'hostname HTTPS listener refusal'
: > "$FAKE_NGINX_EXTRA_CONF"


rm -f "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf"
cat > "${CLOUDFLARE_VHOST_DIR}/proxy.example.com.conf" <<'EOF'
server {
    listen 80;
    server_name proxy.example.com;
}
server {
    listen 192.0.2.10:443 ssl;
    server_name proxy.example.com;
}
EOF
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'incomplete AOP proxy-only refusal'

cloudflare_aop_set enable proxy.example.com "${TEST_TMP}/aop-ca.pem" \
    > "${TEST_TMP}/proxy-aop-enable.out"
cat > "$FAKE_NGINX_EXTRA_CONF" <<'EOF'
server {
    listen 443 ssl;
    server_name external-direct.example.com;
}
EOF
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'complete-config wildcard listener refusal'
: > "$FAKE_NGINX_EXTRA_CONF"

: > "$FAKE_NFT_ACTIVE"
printf '%s\n' 'operator-managed table' > "$FAKE_NFT_RULESET"
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'unmanaged proxy-only table refusal'
assert_line 'operator-managed table' "$FAKE_NFT_RULESET" \
    'unmanaged proxy-only table preservation'
rm -f "$FAKE_NFT_ACTIVE" "$FAKE_NFT_RULESET"
printf 'TERM\tenable lnmp-cloudflare-proxy\n' > "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
set +e
bash -c '
    source "$1/versions.conf"
    source "$1/lib/common.sh"
    source "$1/lib/vhost_security.sh"
    source "$1/lib/cloudflare.sh"
    cloudflare_proxy_enable 192.0.2.10:443
' _ "$REPO_DIR" >/dev/null 2>&1
rc=$?
set -e
assert_eq 143 "$rc" 'proxy-only interrupted persistence code'
shopt -s nullglob
signal_states=("${CLOUDFLARE_PROXY_STATE_DIR}"/*.listener)
assert_eq 0 "${#signal_states[@]}" 'proxy-only interrupted listener state count'
[[ ! -e "$FAKE_NFT_ACTIVE" ]] || fail 'proxy-only interruption left runtime table'
[[ ! -e "$CLOUDFLARE_PROXY_RULES_FILE" ]] || fail 'proxy-only interruption left rules'
[[ ! -e "$CLOUDFLARE_PROXY_SERVICE" ]] || fail 'proxy-only interruption left service'
[[ ! -e "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || fail 'proxy-only interruption left snapshot'

printf '%s\n' 'enable lnmp-cloudflare-proxy' > "$FAKE_SYSTEMCTL_FAIL_ONCE"
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'proxy-only persistence failure'
[[ ! -e "$FAKE_NFT_ACTIVE" ]] || fail 'persistence failure left proxy-only table'
[[ ! -e "$CLOUDFLARE_PROXY_RULES_FILE" ]] || fail 'persistence failure left rules'
[[ ! -e "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || fail 'persistence failure left snapshot'

: > "$FAKE_NFT_FAIL_ONCE"
set +e
cloudflare_proxy_enable 192.0.2.10:443 >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'proxy-only nft apply failure'
[[ ! -e "$FAKE_NFT_ACTIVE" ]] || fail 'nft apply failure left proxy-only table'
[[ ! -e "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || fail 'nft apply failure left snapshot'


cloudflare_proxy_enable 192.0.2.10:443 > "${TEST_TMP}/proxy-enable.out"
grep -Fq 'ip daddr 192.0.2.10 tcp dport 443 ip saddr @cloudflare_v4 accept' \
    "$FAKE_NFT_RULESET" || fail 'proxy-only Cloudflare accept rule missing'
grep -Fq 'ip daddr 192.0.2.10 tcp dport 443 drop' "$FAKE_NFT_RULESET" \
    || fail 'proxy-only catch-all drop missing'
[[ -f "$CLOUDFLARE_PROXY_RULES_FILE" ]] || fail 'persistent proxy-only rules missing'
[[ -f "$CLOUDFLARE_PROXY_SERVICE" ]] || fail 'persistent proxy-only service missing'
grep -Fq 'delete table inet lnmp_cloudflare_proxy' "$CLOUDFLARE_PROXY_RULES_FILE" \
    && fail 'persistent proxy-only rules require a pre-existing table'
[[ -f "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || fail 'proxy-only live snapshot missing'

set +e
cloudflare_aop_set disable proxy.example.com >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'AOP disable while proxy-only active'
assert_line '    ssl_verify_client on;' \
    "${CLOUDFLARE_VHOST_DIR}/proxy.example.com.conf" 'active proxy AOP preservation'

cp "${TEST_TMP}/base-v4" "$FAKE_V4"
printf '%s\n' '8.8.4.0/24' >> "$FAKE_V4"
cp "${TEST_TMP}/base-v6" "$FAKE_V6"
cp "$CLOUDFLARE_REAL_IP_FILE" "${TEST_TMP}/proxy-real-ip-before"
cp "$CLOUDFLARE_PROXY_RULES_FILE" "${TEST_TMP}/proxy-persist-before"
cp "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" "${TEST_TMP}/proxy-live-before"
: > "$FAKE_NFT_FAIL_ONCE"
set +e
cloudflare_real_ip_update >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'proxy range nft refresh failure'
cmp -s "${TEST_TMP}/proxy-real-ip-before" "$CLOUDFLARE_REAL_IP_FILE" \
    || fail 'failed proxy refresh changed real-IP config'
cmp -s "${TEST_TMP}/proxy-persist-before" "$CLOUDFLARE_PROXY_RULES_FILE" \
    || fail 'failed proxy refresh changed persistent rules'
cmp -s "${TEST_TMP}/proxy-live-before" "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" \
    || fail 'failed proxy refresh changed live snapshot'

cloudflare_real_ip_update > "${TEST_TMP}/proxy-ranges-update.out"
grep -Fq '8.8.4.0/24' "$FAKE_NFT_RULESET" \
    || fail 'runtime proxy-only ranges were not refreshed'
grep -Fq '8.8.4.0/24' "$CLOUDFLARE_PROXY_RULES_FILE" \
    || fail 'persistent proxy-only ranges were not refreshed'

printf '%s\n' 'tampered live table' > "$FAKE_NFT_RULESET"
set +e
cloudflare_proxy_inspect >/dev/null 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'proxy-only live drift detection'
cp "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" "$FAKE_NFT_RULESET"
cloudflare_proxy_inspect >/dev/null
cloudflare_proxy_disable 192.0.2.10:443 > "${TEST_TMP}/proxy-disable.out"
[[ ! -e "$FAKE_NFT_ACTIVE" ]] || fail 'proxy-only nftables table remains after disable'
[[ ! -e "$CLOUDFLARE_PROXY_RULES_FILE" ]] || fail 'proxy-only rules remain after disable'
[[ ! -e "$CLOUDFLARE_PROXY_SERVICE" ]] || fail 'proxy-only service remains after disable'
cloudflare_aop_set disable proxy.example.com > "${TEST_TMP}/proxy-aop-disable.out"
[[ ! -e "${CLOUDFLARE_AOP_DIR}/proxy.example.com.ca.pem" ]] \
    || fail 'proxy AOP CA remains after disable'

echo 'cloudflare integration behavior tests passed'
