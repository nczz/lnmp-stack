#!/usr/bin/env bash
# shellcheck disable=SC2034
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_line() {
    local line="$1" file="$2" label="$3"
    grep -Fqx -- "$line" "$file" || fail "${label}: missing '${line}'"
}

file_mode() {
    local file="$1" mode
    if mode=$(stat -c '%a' "$file" 2>/dev/null); then
        printf '%s' "$mode"
    else
        stat -f '%Lp' "$file"
    fi
}

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/nginx.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/mysql.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/php.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/versions.conf"

cur_dir="$REPO_DIR"
LOG_FILE="${TEST_TMP}/test.log"
[[ "$SECURITY_BASELINE_DATE" = '2026-12-08' ]] || fail 'security baseline review date is stale'
[[ "$OPENSSL_VER" = '3.5.10' ]] || fail 'OpenSSL must use the official 3.5.10 security release'
[[ "$OPENSSL_TARGET_LABEL" = "$OPENSSL_VER" ]] || fail 'official OpenSSL release must not use a patched target label'
[[ ${#OPENSSL_PATCH_URLS[@]} -eq 0 ]] || fail 'official OpenSSL release must not carry downstream patches'
[[ ${#OPENSSL_PATCH_SHA256S[@]} -eq 0 ]] || fail 'official OpenSSL release must not carry patch checksums'

PHP_FASTCGI="${REPO_DIR}/conf/nginx/php_fastcgi.conf"
assert_line "try_files \$uri =404;" "$PHP_FASTCGI" 'shared PHP script guard'
assert_line 'fastcgi_pass unix:/tmp/php-cgi.sock;' "$PHP_FASTCGI" 'shared PHP-FPM socket'
assert_line 'include fastcgi.conf;' "$PHP_FASTCGI" 'shared FastCGI parameters'

WORDPRESS_REWRITE="${REPO_DIR}/conf/rewrite/wordpress.conf"
assert_line 'if ($uri = /wp-content/plugins) { return 404; }' \
    "$WORDPRESS_REWRITE" 'WordPress plugin directory guard'
assert_line 'if ($uri = /wp-content/plugins/) { return 404; }' \
    "$WORDPRESS_REWRITE" 'WordPress plugin directory slash guard'
assert_line 'if ($uri ~* ^/wp-content/plugins/[^/]+/readme\.txt$) { return 404; }' \
    "$WORDPRESS_REWRITE" 'WordPress plugin readme guard'

DEFAULT_VHOST="${REPO_DIR}/conf/nginx/default_vhost.conf"
assert_line '    listen 80 default_server;' "$DEFAULT_VHOST" 'unknown HTTP host listener'
assert_line '    return 444;' "$DEFAULT_VHOST" 'unknown HTTP host rejection'
if grep -Fq 'location ~ \.php' "$DEFAULT_VHOST"; then
    fail 'unknown HTTP hosts must not reach PHP-FPM'
fi

LOG_DIR="${TEST_TMP}/wwwlogs"
LOGROTATE_DEST="${TEST_TMP}/logrotate/lnmp"
LNMP_LOG_DIR="$LOG_DIR" \
LNMP_LOGROTATE_DEST="$LOGROTATE_DEST" \
LNMP_LOG_DIR_OWNER="$(id -u)" \
LNMP_LOG_OWNER="$(id -u)" \
LNMP_LOG_GROUP="$(id -g)" \
    _provision_service_logs
[[ "$(file_mode "$LOG_DIR")" = 750 ]] || fail 'service log directory mode must be 0750'
for log_name in access_nginx error_nginx php-fpm php-fpm-slow php_errors php_mail; do
    log_file="${LOG_DIR}/${log_name}.log"
    [[ -f "$log_file" ]] || fail "missing provisioned log: ${log_name}.log"
    [[ "$(file_mode "$log_file")" = 640 ]] || fail "${log_name}.log mode must be 0640"
done
[[ "$(file_mode "$LOGROTATE_DEST")" = 644 ]] || fail 'logrotate policy mode must be 0644'
assert_line '    daily' "$LOGROTATE_DEST" 'daily log rotation'
assert_line '    rotate 365' "$LOGROTATE_DEST" '365 retained rotations'
assert_line '    maxage 365' "$LOGROTATE_DEST" '365-day maximum age'
assert_line '    create 0640 www www' "$LOGROTATE_DEST" 'rotated log permissions'
if command -v logrotate >/dev/null; then
    LOGROTATE_PARSE_CONFIG="${TEST_TMP}/logrotate-parse.conf"
    sed "s/create 0640 www www/create 0640 $(id -un) $(id -gn)/" \
        "$LOGROTATE_DEST" > "$LOGROTATE_PARSE_CONFIG"
    logrotate --debug "$LOGROTATE_PARSE_CONFIG" >/dev/null
fi

MYSQL_INNODB_BUFFER_POOL=512
MYSQL_MAX_CONNECTIONS=200
Timezone=UTC
DB_Type=mariadb
MYSQL_CONF_DEST="${TEST_TMP}/mariadb.cnf"
_deploy_mysql_conf /srv/mariadb
assert_line 'bind-address = 127.0.0.1' "$MYSQL_CONF_DEST" 'MariaDB loopback listener'
if grep -Fq 'mysqlx-bind-address' "$MYSQL_CONF_DEST"; then
    fail 'MariaDB config must not contain the MySQL-only X Protocol option'
fi
if grep -Fq '{{' "$MYSQL_CONF_DEST"; then
    fail 'MariaDB config contains an unresolved template placeholder'
fi

DB_Type=mysql
MYSQL_CONF_DEST="${TEST_TMP}/mysql.cnf"
_deploy_mysql_conf /srv/mysql
assert_line 'bind-address = 127.0.0.1' "$MYSQL_CONF_DEST" 'MySQL loopback listener'
assert_line 'mysqlx-bind-address = 127.0.0.1' "$MYSQL_CONF_DEST" 'MySQL X Protocol loopback listener'
if grep -Fq '{{' "$MYSQL_CONF_DEST"; then
    fail 'MySQL config contains an unresolved template placeholder'
fi

FAKE_PHP="${TEST_TMP}/php"
cat > "$FAKE_PHP" <<'EOF'
#!/usr/bin/env bash
grep -Fqx 'session.upload_progress.enabled=0' "$PHP_SECURITY_INI" \
    && grep -Fqx 'zend.exception_ignore_args=On' "$PHP_SECURITY_INI"
EOF
chmod +x "$FAKE_PHP"
PHP_CONFIG_DEST_DIR="${TEST_TMP}/php-etc"
PHP_CONFIG_PHP_BIN="$FAKE_PHP"
PHP_SECURITY_INI="${PHP_CONFIG_DEST_DIR}/php.d/99-lnmp-security.ini"
export PHP_SECURITY_INI
_enforce_php_security_baseline
assert_line 'zend.exception_ignore_args=On' "$PHP_SECURITY_INI" 'exception argument redaction'

printf 'security_baseline_test: PASS\n'
