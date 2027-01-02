#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    [[ "$actual" = "$expected" ]] || fail "${label}: expected '${expected}', got '${actual}'"
}

assert_line() {
    local expected="$1" file="$2" label="$3"
    grep -Fqx -- "$expected" "$file" || fail "${label}: missing '${expected}'"
}

FAKE_BIN="${TEST_TMP}/bin"
VHOST_DIR="${TEST_TMP}/nginx/vhost"
REWRITE_DIR="${TEST_TMP}/nginx/rewrite"
WEBROOT_BASE="${TEST_TMP}/www"
BACKUP_ROOT="${TEST_TMP}/backups"
NGINX_COUNT="${TEST_TMP}/nginx.count"
NGINX_LOG="${TEST_TMP}/nginx.log"
SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
mkdir -p "$FAKE_BIN" "$VHOST_DIR" "$REWRITE_DIR" "$WEBROOT_BASE"
: > "${REWRITE_DIR}/none.conf"

cat > "${FAKE_BIN}/nginx" <<'EOF'
#!/usr/bin/env bash
count=0
[[ ! -f "$FAKE_NGINX_COUNT" ]] || count=$(cat "$FAKE_NGINX_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FAKE_NGINX_COUNT"
printf '%s\n' "$*" >> "$FAKE_NGINX_LOG"
[[ "${FAKE_NGINX_FAIL_ON:-}" != "$count" ]]
EOF
cat > "${FAKE_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SYSTEMCTL_LOG"
exit 0
EOF
chmod +x "${FAKE_BIN}/nginx" "${FAKE_BIN}/systemctl"
export FAKE_NGINX_COUNT="$NGINX_COUNT" FAKE_NGINX_LOG="$NGINX_LOG"
export FAKE_SYSTEMCTL_LOG="$SYSTEMCTL_LOG"

run_vhost() {
    env LNMP_ASSUME_YES=1 \
        VHOST_DIR="$VHOST_DIR" REWRITE_DIR="$REWRITE_DIR" \
        WEBROOT_BASE="$WEBROOT_BASE" WEB_OWNER="$(id -u):$(id -g)" \
        LNMP_BACKUP_ROOT="$BACKUP_ROOT" \
        NGINX_BIN="${FAKE_BIN}/nginx" SYSTEMCTL_BIN="${FAKE_BIN}/systemctl" \
        bash "${REPO_DIR}/tools/vhost.sh" "$@"
}

run_vhost add example.com --domains 'www.example.com' --rewrite none \
    --canonical-domain example.com > "${TEST_TMP}/add.out"
CONF="${VHOST_DIR}/example.com.conf"
assert_line '# canonical-domain: example.com' "$CONF" 'canonical metadata'
grep -Fq 'map "$host:$uri" $lnmp_canonical_' "$CONF" \
    || fail 'canonical host map missing'
assert_line '    ~^www\.example\.com:/\.well-known/acme-challenge/ 0;' \
    "$CONF" 'ACME redirect exemption'
assert_line '    ~^www\.example\.com: 1;' "$CONF" 'alias redirect selection'
assert_line '        return 301 $scheme://example.com$request_uri;' \
    "$CONF" 'HTTP scheme-preserving canonical redirect'
assert_eq 1 "$(grep -Fc '# LNMP CANONICAL DOMAIN BEGIN' "$CONF")" \
    'canonical map count'
assert_eq 1 "$(grep -Fc '# LNMP CANONICAL REDIRECT BEGIN' "$CONF")" \
    'HTTP canonical redirect count'

set +e
run_vhost add invalid.example.com --domains 'www.invalid.example.com' --rewrite none \
    --canonical-domain absent.example.com > "${TEST_TMP}/invalid.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'undeclared canonical domain exit code'
[[ ! -e "${VHOST_DIR}/invalid.example.com.conf" ]] \
    || fail 'invalid canonical vhost config was written'
[[ ! -e "${WEBROOT_BASE}/invalid.example.com" ]] \
    || fail 'invalid canonical webroot was created'

WILDCARD_CONF="${VHOST_DIR}/wildcard.example.com.conf"
cat > "$WILDCARD_CONF" <<'EOF'
server {
    listen 80;
    server_name wildcard.example.com *.wildcard.example.com;
}
EOF
set +e
env REPO_DIR="$REPO_DIR" WILDCARD_CONF="$WILDCARD_CONF" \
    bash -c '
        set -euo pipefail
        source "$REPO_DIR/lib/common.sh"
        source "$REPO_DIR/lib/vhost_canonical.sh"
        vhost_canonical_render_file "$WILDCARD_CONF" "${WILDCARD_CONF}.out" wildcard.example.com
    ' > "${TEST_TMP}/wildcard.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'wildcard canonical policy exit code'
rm -f "$WILDCARD_CONF" "${WILDCARD_CONF}.out"

run_vhost canonical example.com --to www.example.com > "${TEST_TMP}/reverse.out"
assert_line '# canonical-domain: www.example.com' "$CONF" 'updated canonical metadata'
assert_line '        return 301 $scheme://www.example.com$request_uri;' \
    "$CONF" 'reverse canonical redirect'
REVERSE_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/reverse.out")
assert_eq completed "$(cat "${REVERSE_BACKUP}/status")" 'successful update status'

cp "$CONF" "${TEST_TMP}/before-failed-update"
current=$(cat "$NGINX_COUNT")
set +e
FAKE_NGINX_FAIL_ON=$((current + 2)) run_vhost canonical example.com --to example.com \
    > "${TEST_TMP}/rollback.out" 2>&1
rc=$?
set -e
assert_eq 75 "$rc" 'rejected canonical update exit code'
cmp -s "$CONF" "${TEST_TMP}/before-failed-update" \
    || fail 'rejected canonical update did not restore the original vhost'
ROLLBACK_STATUS=$(find "$BACKUP_ROOT" -type f -name status -exec grep -l '^rolled-back$' {} + \
    | tail -n 1)
[[ -n "$ROLLBACK_STATUS" ]] || fail 'rolled-back canonical transaction status missing'

run_vhost canonical example.com --off > "${TEST_TMP}/off.out"
if grep -Fq 'LNMP CANONICAL' "$CONF"; then
    fail 'canonical markers remained after disable'
fi
if grep -Fq 'return 301 $scheme://www.example.com$request_uri;' "$CONF"; then
    fail 'canonical redirect remained after disable'
fi
run_vhost canonical example.com --off > "${TEST_TMP}/off-idempotent.out"
grep -Fq 'already disabled' "${TEST_TMP}/off-idempotent.out" \
    || fail 'canonical disable is not idempotent'

echo 'PASS: canonical-domain behavior tests'
