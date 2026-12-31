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
export CLOUDFLARE_REAL_IP_FILE="${LNMP_NGINX_CONF_DIR}/security/edge.d/cloudflare-real-ip.conf"
export CLOUDFLARE_NGINX_BIN="${TEST_TMP}/bin/nginx"
export CLOUDFLARE_SYSTEMCTL="${TEST_TMP}/bin/systemctl"
export CLOUDFLARE_CURL_BIN="${TEST_TMP}/bin/curl"
export CLOUDFLARE_IPS_V4_URL='https://fixtures.invalid/ips-v4'
export CLOUDFLARE_AOP_DIR="${TEST_TMP}/etc/cloudflare/aop"
export CLOUDFLARE_VHOST_DIR="${LNMP_NGINX_CONF_DIR}/vhost"
export CLOUDFLARE_IPS_V6_URL='https://fixtures.invalid/ips-v6'
export FAKE_V4="${TEST_TMP}/ips-v4"
export FAKE_V6="${TEST_TMP}/ips-v6"
export FAKE_NGINX_FAIL_ONCE="${TEST_TMP}/nginx-fail-once"
export FAKE_CURL_LOG="${TEST_TMP}/curl.log"
export FAKE_CURL_FAIL_DEFAULT_V6="${TEST_TMP}/curl-fail-default-v6"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export CLOUDFLARE_PROXY_STATE_DIR="${TEST_TMP}/proxy-state"
export CLOUDFLARE_PROXY_RULES_FILE="${TEST_TMP}/proxy/cloudflare-proxy.nft"
export CLOUDFLARE_PROXY_SERVICE="${TEST_TMP}/proxy/lnmp-cloudflare-proxy.service"
export CLOUDFLARE_PROXY_LIVE_SNAPSHOT="${CLOUDFLARE_PROXY_STATE_DIR}/live.rules"
export CLOUDFLARE_NFT_BIN="${TEST_TMP}/bin/nft"
export FAKE_NFT_ACTIVE="${TEST_TMP}/nft-active"
export FAKE_NFT_RULESET="${TEST_TMP}/nft-ruleset"
export FAKE_NFT_FAIL_ONCE="${TEST_TMP}/nft-fail-once"
export FAKE_NGINX_EXTRA_CONF="${TEST_TMP}/nginx-extra.conf"
export FAKE_SYSTEMCTL_FAIL_ONCE="${TEST_TMP}/systemctl-fail-once"
export FAKE_SYSTEMCTL_SIGNAL_ONCE="${TEST_TMP}/systemctl-signal-once"
export CLOUDFLARE_EDGE_SYNC_BIN="${TEST_TMP}/legacy-edge/bin/worker"
export CLOUDFLARE_EDGE_SYNC_CONFIG="${TEST_TMP}/legacy-edge/etc/worker.yaml"
export CLOUDFLARE_EDGE_SYNC_SERVICE="${TEST_TMP}/legacy-edge/systemd/worker.service"
export CLOUDFLARE_EDGE_SYNC_STATE="${TEST_TMP}/legacy-edge/state"
export FAKE_EDGE_SYNC_ACTIVE="${TEST_TMP}/legacy-edge-active"
export FAKE_EDGE_SYNC_ENABLED="${TEST_TMP}/legacy-edge-enabled"
export FAKE_EDGE_SYNC_LOG="${TEST_TMP}/legacy-edge.log"
export LNMP_STATE_DIR="${TEST_TMP}/lnmp-state"
export LNMP_VERSION_STATE="${LNMP_STATE_DIR}/installed-versions"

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
if [[ "$*" = 'stop crowdsec-cloudflare-worker-bouncer' ]]; then
    rm -f "$FAKE_EDGE_SYNC_ACTIVE"
fi
if [[ "$*" = 'start crowdsec-cloudflare-worker-bouncer' ]]; then
    : > "$FAKE_EDGE_SYNC_ACTIVE"
fi
if [[ "$*" = 'disable crowdsec-cloudflare-worker-bouncer' ]]; then
    rm -f "$FAKE_EDGE_SYNC_ENABLED"
fi
if [[ "$*" = 'enable crowdsec-cloudflare-worker-bouncer' ]]; then
    : > "$FAKE_EDGE_SYNC_ENABLED"
fi
if [[ "$*" = 'is-active --quiet crowdsec-cloudflare-worker-bouncer' ]]; then
    [[ -f "$FAKE_EDGE_SYNC_ACTIVE" ]]
    exit
fi
if [[ "$*" = 'is-enabled --quiet crowdsec-cloudflare-worker-bouncer' ]]; then
    [[ -f "$FAKE_EDGE_SYNC_ENABLED" ]]
    exit
fi
exit 0
EOF
cat > "$CLOUDFLARE_CURL_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
output=''
url=''
ipv4=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ipv4) ipv4=1; shift ;;
        --output) output="$2"; shift 2 ;;
        http*) url="$1"; shift ;;
        *) shift ;;
    esac
done
if [[ -f "$FAKE_CURL_FAIL_DEFAULT_V6" && "$url" = *ips-v6 && "$ipv4" -eq 0 ]]; then
    rm -f "$FAKE_CURL_FAIL_DEFAULT_V6"
    exit 22
fi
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
    "$CLOUDFLARE_CURL_BIN" "$CLOUDFLARE_NFT_BIN"
nginx_reload_wait() {
    "$1" reload "${2:-nginx}"
}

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
truncate -s -1 "$FAKE_V4"
truncate -s -1 "$FAKE_V6"
: > "$FAKE_CURL_FAIL_DEFAULT_V6"

cloudflare_real_ip_update > "${TEST_TMP}/update.out"
assert_eq 3 "$(wc -l < "$FAKE_CURL_LOG" | tr -d ' ')" \
    'Cloudflare download attempt count'
assert_eq 1 "$(awk '/--ipv4/ { count++ } END { print count + 0 }' "$FAKE_CURL_LOG")" \
    'Cloudflare IPv4 fallback count'
assert_eq 1 "$(awk '/--ipv4/ && /ips-v6$/ { count++ } END { print count + 0 }' \
    "$FAKE_CURL_LOG")" 'Cloudflare IPv6-list IPv4 fallback'
assert_eq 22 "$(grep -c '^set_real_ip_from ' "$CLOUDFLARE_REAL_IP_FILE")" 'trusted range count'
assert_line 'real_ip_header CF-Connecting-IP;' "$CLOUDFLARE_REAL_IP_FILE" 'real IP header'
assert_line 'real_ip_recursive off;' "$CLOUDFLARE_REAL_IP_FILE" 'single trusted hop'
cp "$CLOUDFLARE_REAL_IP_FILE" "${TEST_TMP}/known-good.conf"
cloudflare_real_ip_inspect
# A file with the directives but no trusted range leaves Nginx on the proxy address.
grep -v '^set_real_ip_from ' "${TEST_TMP}/known-good.conf" > "${TEST_TMP}/no-ranges.conf"
cp "${TEST_TMP}/no-ranges.conf" "$CLOUDFLARE_REAL_IP_FILE"
if cloudflare_real_ip_inspect > /dev/null 2>&1; then
    fail 'real-IP inspection accepted a file without trusted ranges'
fi
cp "${TEST_TMP}/known-good.conf" "$CLOUDFLARE_REAL_IP_FILE"
cp "${TEST_TMP}/base-v4" "$FAKE_V4"
cp "${TEST_TMP}/base-v6" "$FAKE_V6"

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
    nginx_reload_wait() { "$1" reload "${2:-nginx}"; }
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
chmod 0600 "${TEST_TMP}/aop-ca.key"
chmod 0644 "${TEST_TMP}/aop-ca.pem"
ln -s "${TEST_TMP}/aop-ca.pem" "${TEST_TMP}/aop-ca-link.pem"
set +e
cloudflare_aop_set enable edge.example.com "${TEST_TMP}/aop-ca-link.pem" \
    >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'AOP symlink source refusal'
cmp -s "${TEST_TMP}/aop-original.conf" "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" \
    || fail 'rejected AOP symlink changed vhost'
[[ ! -e "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'rejected AOP symlink installed CA'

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
    nginx_reload_wait() { "$1" reload "${2:-nginx}"; }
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
set +e
cloudflare_aop_cleanup_orphan edge.example.com >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'active AOP orphan cleanup refusal'
cloudflare_aop_set disable edge.example.com > "${TEST_TMP}/aop-disable.out"
cmp -s "${TEST_TMP}/aop-original.conf" "${CLOUDFLARE_VHOST_DIR}/edge.example.com.conf" \
    || fail 'AOP disable did not restore vhost content'
[[ ! -e "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'AOP disable left CA installed'

install -d -m 0750 "$CLOUDFLARE_AOP_DIR"
install -m 0644 "${TEST_TMP}/aop-ca.pem" \
    "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem"
: > "$CLOUDFLARE_PROXY_STATE_DIR"
set +e
cloudflare_aop_cleanup_orphan edge.example.com >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'malformed proxy state path AOP cleanup refusal'
[[ -f "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'malformed proxy state cleanup removed AOP CA'
rm -f "$CLOUDFLARE_PROXY_STATE_DIR"
cloudflare_aop_cleanup_orphan edge.example.com > "${TEST_TMP}/aop-cleanup.out"
[[ ! -e "${CLOUDFLARE_AOP_DIR}/edge.example.com.ca.pem" ]] \
    || fail 'orphan AOP cleanup left CA installed'
AOP_CLEANUP_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/aop-cleanup.out")
assert_eq completed "$(cat "${AOP_CLEANUP_BACKUP}/status")" \
    'orphan AOP cleanup status'

mkdir -p "$(dirname "$CLOUDFLARE_EDGE_SYNC_BIN")" \
    "$(dirname "$CLOUDFLARE_EDGE_SYNC_CONFIG")" \
    "$(dirname "$CLOUDFLARE_EDGE_SYNC_SERVICE")" \
    "$CLOUDFLARE_EDGE_SYNC_STATE" "$LNMP_STATE_DIR"
cat > "$CLOUDFLARE_EDGE_SYNC_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_EDGE_SYNC_LOG"
[[ "$*" = "-d -c $CLOUDFLARE_EDGE_SYNC_CONFIG" \
    && "${FAKE_EDGE_SYNC_FAIL:-0}" != 1 ]]
EOF
chmod 0755 "$CLOUDFLARE_EDGE_SYNC_BIN"
printf '%s\n' 'legacy private config' > "$CLOUDFLARE_EDGE_SYNC_CONFIG"
chmod 0600 "$CLOUDFLARE_EDGE_SYNC_CONFIG"
: > "$CLOUDFLARE_EDGE_SYNC_SERVICE"
: > "$FAKE_EDGE_SYNC_ACTIVE"
: > "$FAKE_EDGE_SYNC_ENABLED"
export FAKE_EDGE_SYNC_FAIL=1
set +e
cloudflare_edge_sync_cleanup > "${TEST_TMP}/edge-sync-cleanup-fail.out" 2>&1
rc=$?
set -e
unset FAKE_EDGE_SYNC_FAIL
assert_eq 75 "$rc" 'legacy edge-sync remote cleanup failure code'
[[ -f "$FAKE_EDGE_SYNC_ACTIVE" && -f "$FAKE_EDGE_SYNC_ENABLED" ]] \
    || fail 'failed legacy remote cleanup did not restore service state'
[[ -f "$CLOUDFLARE_EDGE_SYNC_BIN" && -f "$CLOUDFLARE_EDGE_SYNC_CONFIG" ]] \
    || fail 'failed legacy remote cleanup removed recovery files'
EDGE_FAILED_BACKUP=$(awk -F 'Backup: ' '/Backup: / {print $2}' \
    "${TEST_TMP}/edge-sync-cleanup-fail.out")
assert_eq remote-cleanup-unknown-rolled-back \
    "$(cat "${EDGE_FAILED_BACKUP}/status")" \
    'legacy edge-sync remote failure rollback status'
printf '%s\n' 'CROWDSEC_CLOUDFLARE_WORKER=0.0.18' > "$LNMP_VERSION_STATE"
cloudflare_edge_sync_cleanup > "${TEST_TMP}/edge-sync-cleanup.out"
assert_line "-d -c $CLOUDFLARE_EDGE_SYNC_CONFIG" "$FAKE_EDGE_SYNC_LOG" \
    'legacy remote Worker cleanup invocation'
[[ ! -e "$CLOUDFLARE_EDGE_SYNC_BIN" \
    && ! -e "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
    && ! -e "$CLOUDFLARE_EDGE_SYNC_SERVICE" \
    && ! -e "$CLOUDFLARE_EDGE_SYNC_STATE" ]] \
    || fail 'legacy edge-sync local state survived successful cleanup'
if grep -Fq 'CROWDSEC_CLOUDFLARE_WORKER=' "$LNMP_VERSION_STATE"; then
    fail 'legacy edge-sync version state survived cleanup'
fi
EDGE_CLEANUP_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/edge-sync-cleanup.out")
assert_eq completed "$(cat "${EDGE_CLEANUP_BACKUP}/status")" \
    'legacy edge-sync cleanup status'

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
printf 'TERM\tenable --now lnmp-cloudflare-proxy\n' > "$FAKE_SYSTEMCTL_SIGNAL_ONCE"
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

printf '%s\n' 'enable --now lnmp-cloudflare-proxy' > "$FAKE_SYSTEMCTL_FAIL_ONCE"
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
grep -Fq 'RequiredBy=nginx.service' "$CLOUDFLARE_PROXY_SERVICE" \
    || fail 'persistent proxy-only service is not required by Nginx'
grep -Fq 'destroy table inet lnmp_cloudflare_proxy' "$CLOUDFLARE_PROXY_RULES_FILE" \
    || fail 'persistent proxy-only replacement is not atomic'
[[ -f "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || fail 'proxy-only live snapshot missing'

cp "${TEST_TMP}/base-v4" "$FAKE_V4"
cp "${TEST_TMP}/base-v6" "$FAKE_V6"
: > "$FAKE_SYSTEMCTL_LOG"
cloudflare_real_ip_update > "${TEST_TMP}/proxy-reconcile.out"
assert_line 'enable --now lnmp-cloudflare-proxy' "$FAKE_SYSTEMCTL_LOG" \
    'unchanged real-IP update did not reconcile proxy-only persistence'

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
