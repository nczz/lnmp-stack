#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/security_repair.sh"

FAKE_BIN="${TEST_TMP}/bin"
mkdir -p "$FAKE_BIN"
export LOG_FILE="${TEST_TMP}/test.log"

cat > "${FAKE_BIN}/nginx" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_NGINX_LOG}"
count=0
[[ ! -f "${FAKE_NGINX_COUNT}" ]] || count=$(cat "${FAKE_NGINX_COUNT}")
count=$((count + 1))
printf '%s\n' "$count" > "${FAKE_NGINX_COUNT}"
if [[ "${FAKE_NGINX_FAIL_ON:-}" = "$count" ]]; then
    exit 1
fi
EOF
chmod +x "${FAKE_BIN}/nginx"

cat > "${FAKE_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG}"
exit 0
EOF
chmod +x "${FAKE_BIN}/systemctl"

cat > "${FAKE_BIN}/openssl" <<'EOF'
#!/usr/bin/env bash
key='' cert=''
while (( $# > 0 )); do
    case "$1" in
        -keyout) key="$2"; shift 2 ;;
        -out) cert="$2"; shift 2 ;;
        *) shift ;;
    esac
done
[[ -n "$key" && -n "$cert" ]] || exit 1
printf 'test private key\n' > "$key"
printf 'test certificate\n' > "$cert"
EOF
chmod +x "${FAKE_BIN}/openssl"

export FAKE_NGINX_LOG="${TEST_TMP}/nginx.log"
export FAKE_NGINX_COUNT="${TEST_TMP}/nginx.count"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export LNMP_NGINX_BIN="${FAKE_BIN}/nginx"
export LNMP_SYSTEMCTL_BIN="${FAKE_BIN}/systemctl"
export LNMP_OPENSSL_BIN="${FAKE_BIN}/openssl"
export LNMP_DEFAULT_HTTP_TEMPLATE="${REPO_DIR}/conf/nginx/default_vhost.conf"
export LNMP_DEFAULT_TLS_TEMPLATE="${REPO_DIR}/conf/nginx/default_catch_all.conf"

CONF_DIR="${TEST_TMP}/nginx/conf"
BACKUP_ROOT="${TEST_TMP}/backups"
mkdir -p "${CONF_DIR}/vhost" "${CONF_DIR}/ssl"
cat > "${CONF_DIR}/nginx.conf" <<'EOF'
http {
    server {
        listen 80 default_server reuseport;
        server_name _;
        root /home/wwwroot/default;
    }
    include vhost/*.conf;
}
EOF
cat > "${CONF_DIR}/vhost/default.conf" <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    root /home/wwwroot/default;
    location ~ \.php$ { fastcgi_pass unix:/tmp/php-cgi.sock; }
}
EOF
export LNMP_NGINX_CONF_DIR="$CONF_DIR"
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"

_repair_unknown_host_rejection > "${TEST_TMP}/first.out"
cmp -s "$LNMP_DEFAULT_HTTP_TEMPLATE" "${CONF_DIR}/vhost/default.conf" \
    || fail 'HTTP rejecting default was not installed'
cmp -s "$LNMP_DEFAULT_TLS_TEMPLATE" "${CONF_DIR}/default_catch_all.conf" \
    || fail 'TLS rejecting default was not installed'
grep -Fq 'listen 80 reuseport;' "${CONF_DIR}/nginx.conf" \
    || fail 'legacy HTTP listener did not retain reuseport'
if grep -Fq 'default_server' "${CONF_DIR}/nginx.conf"; then
    fail 'legacy HTTP listener retained default_server'
fi
[[ "$(grep -Fc 'include default_catch_all.conf;' "${CONF_DIR}/nginx.conf")" = 1 ]] \
    || fail 'TLS catch-all include was not installed exactly once'
[[ -f "${CONF_DIR}/ssl/default.crt" && -f "${CONF_DIR}/ssl/default.key" ]] \
    || fail 'default TLS certificate pair was not created'
[[ "$(file_mode "${CONF_DIR}/ssl/default.key")" = 600 ]] || fail 'default TLS key mode is not 0600'
[[ "$(file_mode "${CONF_DIR}/ssl/default.crt")" = 644 ]] || fail 'default TLS certificate mode is not 0644'
[[ "$(grep -Fc 'reload nginx' "$FAKE_SYSTEMCTL_LOG")" = 1 ]] || fail 'successful repair reload count'
BACKUP_DIR=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$BACKUP_DIR" && "$(cat "${BACKUP_DIR}/status")" = completed ]] \
    || fail 'completed backup lifecycle status missing'

_repair_unknown_host_rejection > "${TEST_TMP}/second.out"
[[ "$(grep -Fc 'reload nginx' "$FAKE_SYSTEMCTL_LOG")" = 1 ]] \
    || fail 'idempotent repair reloaded Nginx'
grep -Fq 'already current' "${TEST_TMP}/second.out" || fail 'idempotent status missing'

ROLLBACK_CONF="${TEST_TMP}/rollback/conf"
ROLLBACK_BACKUPS="${TEST_TMP}/rollback/backups"
mkdir -p "${ROLLBACK_CONF}/vhost" "${ROLLBACK_CONF}/ssl"
cat > "${ROLLBACK_CONF}/nginx.conf" <<'EOF'
http {
    server {
        listen 80 default_server;
        server_name _;
        return 200;
    }
    include vhost/*.conf;
}
EOF
cp "${ROLLBACK_CONF}/nginx.conf" "${TEST_TMP}/rollback-nginx.before"
cat > "${ROLLBACK_CONF}/vhost/default.conf" <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    return 410;
}
EOF
cp "${ROLLBACK_CONF}/vhost/default.conf" "${TEST_TMP}/rollback.before"
export LNMP_NGINX_CONF_DIR="$ROLLBACK_CONF"
export LNMP_BACKUP_ROOT="$ROLLBACK_BACKUPS"
CURRENT_COUNT=$(cat "$FAKE_NGINX_COUNT")
export FAKE_NGINX_FAIL_ON=$((CURRENT_COUNT + 2))
if _repair_unknown_host_rejection > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'invalid post-change unknown-host configuration did not fail'
fi
cmp -s "${TEST_TMP}/rollback.before" "${ROLLBACK_CONF}/vhost/default.conf" \
    || fail 'original HTTP default was not restored'
cmp -s "${TEST_TMP}/rollback-nginx.before" "${ROLLBACK_CONF}/nginx.conf" \
    || fail 'legacy default listener was not restored'
[[ ! -e "${ROLLBACK_CONF}/default_catch_all.conf" ]] \
    || fail 'new TLS catch-all remained after rollback'
[[ ! -e "${ROLLBACK_CONF}/ssl/default.crt" && ! -e "${ROLLBACK_CONF}/ssl/default.key" ]] \
    || fail 'generated TLS certificate remained after rollback'
ROLLBACK_DIR=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_DIR" && "$(cat "${ROLLBACK_DIR}/status")" = rolled-back ]] \
    || fail 'rollback lifecycle status missing'

printf 'security_unknown_host_test: PASS\n'
