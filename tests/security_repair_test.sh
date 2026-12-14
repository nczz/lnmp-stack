#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_count() {
    local expected="$1" pattern="$2" file="$3" label="$4" actual
    actual=$(grep -Fc "$pattern" "$file" || true)
    [[ "$actual" = "$expected" ]] || fail "${label}: expected ${expected}, got ${actual}"
}

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/security_repair.sh"

CONF_DIR="${TEST_TMP}/nginx/conf"
BACKUP_ROOT="${TEST_TMP}/backups"
FAKE_BIN="${TEST_TMP}/bin"
mkdir -p "${CONF_DIR}/vhost" "$FAKE_BIN"
export LOG_FILE="${TEST_TMP}/test.log"

cat > "${CONF_DIR}/enable-php-pathinfo.conf" <<'EOF'
location ~ [^/]\.php(/|$)
{
    fastcgi_pass unix:/tmp/php-cgi.sock;
    include fastcgi.conf;
    include pathinfo.conf;
}
EOF

printf '%s' 'location ~* \.php(?:/|$) {
    if ($uri !~ \.php$) { return 404; }
    try_files $uri =404;
    fastcgi_pass unix:/tmp/php-cgi.sock;
}' > "${CONF_DIR}/enable-php-current.conf"
cp "${CONF_DIR}/enable-php-current.conf" "${TEST_TMP}/current.before"

cat > "${CONF_DIR}/enable-php-unsafe-case.conf" <<'EOF'
location ~* \.php$ {
    include php_fastcgi.conf;
}
EOF

cat > "${CONF_DIR}/vhost/site.conf" <<'EOF'
server {
    location ~ \.php$ {
        fastcgi_pass unix:/tmp/php-cgi.sock;
        include fastcgi.conf;
    }

    location = /wp-login.php {
        fastcgi_pass unix:/tmp/php-cgi.sock;
        include fastcgi.conf;
    }

    location ~ ^/legacy\.php/ {
        try_files $fastcgi_script_name =404;
        fastcgi_pass unix:/tmp/php-cgi.sock;
    }
}
EOF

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

export FAKE_NGINX_LOG="${TEST_TMP}/nginx.log"
export FAKE_NGINX_COUNT="${TEST_TMP}/nginx.count"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export LNMP_NGINX_CONF_DIR="$CONF_DIR"
export LNMP_NGINX_BIN="${FAKE_BIN}/nginx"
export LNMP_SYSTEMCTL_BIN="${FAKE_BIN}/systemctl"
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"

_repair_php_script_guards > "${TEST_TMP}/first.out"
assert_count 2 "try_files \$uri =404;" "${CONF_DIR}/vhost/site.conf" 'unguarded FastCGI locations'
assert_count 1 "try_files \$fastcgi_script_name =404;" "${CONF_DIR}/vhost/site.conf" 'existing custom guard'
assert_count 1 'location ~* \.php(?:/|$)' "${CONF_DIR}/vhost/site.conf" 'generic PHP case-aware location'
assert_count 1 'if ($uri !~ \.php$) { return 404; }' "${CONF_DIR}/vhost/site.conf" 'generic PHP canonical-case guard'
assert_count 1 'location ~* [^/]\.php(/|$)' "${CONF_DIR}/enable-php-pathinfo.conf" 'path-info case-aware location'
assert_count 1 'if ($uri !~ [^/]\.php(/|$)) { return 404; }' "${CONF_DIR}/enable-php-pathinfo.conf" 'path-info canonical-case guard'
assert_count 1 'location ~* \.php(?:/|$)' "${CONF_DIR}/enable-php-unsafe-case.conf" 'unsafe case-insensitive handler'
assert_count 1 'if ($uri !~ \.php$) { return 404; }' "${CONF_DIR}/enable-php-unsafe-case.conf" 'unsafe handler case guard'
cmp -s "${TEST_TMP}/current.before" "${CONF_DIR}/enable-php-current.conf" \
    || fail 'current config without a final newline was modified'
assert_count 1 'reload nginx' "$FAKE_SYSTEMCTL_LOG" 'successful Nginx reload'
BACKUP_DIR=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$BACKUP_DIR" && -f "${BACKUP_DIR}/manifest" ]] || fail 'backup manifest missing'
[[ "$(cat "${BACKUP_DIR}/status")" = completed ]] || fail 'backup status is not completed'

_repair_php_script_guards > "${TEST_TMP}/second.out"
assert_count 1 'reload nginx' "$FAKE_SYSTEMCTL_LOG" 'idempotent run must not reload Nginx'
grep -Fq 'already current' "${TEST_TMP}/second.out" || fail 'idempotent status missing'

cat > "${CONF_DIR}/vhost/rollback.conf" <<'EOF'
server {
    location ~ \.php$ {
        fastcgi_pass unix:/tmp/php-cgi.sock;
        include fastcgi.conf;
    }
}
EOF
cp "${CONF_DIR}/vhost/rollback.conf" "${TEST_TMP}/rollback.before"
CURRENT_COUNT=$(cat "$FAKE_NGINX_COUNT")
export FAKE_NGINX_FAIL_ON=$((CURRENT_COUNT + 2))
if _repair_php_script_guards > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'invalid post-change configuration did not fail'
fi
cmp -s "${TEST_TMP}/rollback.before" "${CONF_DIR}/vhost/rollback.conf" \
    || fail 'failed configuration was not restored'
ROLLBACK_DIR=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_DIR" && "$(cat "${ROLLBACK_DIR}/status")" = rolled-back ]] \
    || fail 'rollback lifecycle status missing'

unset FAKE_NGINX_FAIL_ON
PREFLIGHT_CONF="${TEST_TMP}/preflight/conf"
mkdir -p "${PREFLIGHT_CONF}/vhost"
cat > "${PREFLIGHT_CONF}/vhost/a-change.conf" <<'EOF'
server {
    location ~ \.php$ {
        fastcgi_pass unix:/tmp/php-cgi.sock;
    }
}
EOF
cp "${PREFLIGHT_CONF}/vhost/a-change.conf" "${TEST_TMP}/preflight.before"
cat > "${PREFLIGHT_CONF}/vhost/z-malformed.conf" <<'EOF'
server {
    location ~ \.php$ {
        fastcgi_pass unix:/tmp/php-cgi.sock;
EOF
export LNMP_NGINX_CONF_DIR="$PREFLIGHT_CONF"
export LNMP_BACKUP_ROOT="${TEST_TMP}/preflight-backups"
if _repair_php_script_guards > "${TEST_TMP}/preflight.out" 2> "${TEST_TMP}/preflight.err"; then
    fail 'malformed later vhost did not stop the repair'
fi
cmp -s "${TEST_TMP}/preflight.before" "${PREFLIGHT_CONF}/vhost/a-change.conf" \
    || fail 'preflight parse failure left a partial configuration change'

printf 'security_repair_test: PASS\n'
