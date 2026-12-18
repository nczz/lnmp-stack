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

PHP_CONFIG_DIR="${TEST_TMP}/php/etc"
SECURITY_INI="${PHP_CONFIG_DIR}/php.d/99-lnmp-security.ini"
FAKE_BIN="${TEST_TMP}/bin"
BACKUP_ROOT="${TEST_TMP}/backups"
mkdir -p "${PHP_CONFIG_DIR}/php.d" "$FAKE_BIN"
cat > "$SECURITY_INI" <<'EOF'
; Existing managed session protection
session.upload_progress.enabled=0
EOF
chmod 0600 "$SECURITY_INI"

cat > "${FAKE_BIN}/php" <<'EOF'
#!/usr/bin/env bash
grep -Fqx 'session.upload_progress.enabled=0' "$LNMP_PHP_SECURITY_INI" \
    && grep -Fqx 'zend.exception_ignore_args=On' "$LNMP_PHP_SECURITY_INI"
EOF
cat > "${FAKE_BIN}/php-fpm" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -t) exit 0 ;;
    -i)
        if grep -Fqx 'session.upload_progress.enabled=0' "$LNMP_PHP_SECURITY_INI" \
                && grep -Fqx 'zend.exception_ignore_args=On' "$LNMP_PHP_SECURITY_INI"; then
            echo 'session.upload_progress.enabled => Off => Off'
            echo 'zend.exception_ignore_args => On => On'
        else
            echo 'session.upload_progress.enabled => On => On'
            echo 'zend.exception_ignore_args => Off => Off'
        fi
        ;;
    *) exit 1 ;;
esac
EOF
cat > "${FAKE_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    is-active) exit 0 ;;
    reload)
        printf 'reload %s\n' "${2:-}" >> "$FAKE_SYSTEMCTL_LOG"
        if [[ -e "${FAKE_RELOAD_FAIL_ONCE:-/nonexistent}" ]]; then
            rm -f "$FAKE_RELOAD_FAIL_ONCE"
            exit 1
        fi
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "${FAKE_BIN}/php" "${FAKE_BIN}/php-fpm" "${FAKE_BIN}/systemctl"

export LOG_FILE="${TEST_TMP}/test.log"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export LNMP_PHP_CONFIG_DIR="$PHP_CONFIG_DIR"
export LNMP_PHP_SECURITY_INI="$SECURITY_INI"
export LNMP_PHP_BIN="${FAKE_BIN}/php"
export LNMP_PHP_FPM_BIN="${FAKE_BIN}/php-fpm"
export LNMP_SYSTEMCTL_BIN="${FAKE_BIN}/systemctl"
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"
TEST_UID="$(id -u)"
TEST_GID="$(id -g)"
export LNMP_PHP_SECURITY_OWNER="$TEST_UID"
export LNMP_PHP_SECURITY_GROUP="$TEST_GID"

_repair_php_security_baseline > "${TEST_TMP}/first.out"
grep -Fqx 'session.upload_progress.enabled=0' "$SECURITY_INI" \
    || fail 'existing managed security setting was not preserved'
[[ "$(grep -Fxc 'zend.exception_ignore_args=On' "$SECURITY_INI")" = 1 ]] \
    || fail 'exception argument privacy was not enabled exactly once'
[[ "$(file_mode "$SECURITY_INI")" = 644 ]] || fail 'security overlay mode is not 0644'
[[ "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" = 1 ]] \
    || fail 'PHP-FPM was not reloaded exactly once'
BACKUP_DIR=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$BACKUP_DIR" && "$(cat "${BACKUP_DIR}/status")" = completed ]] \
    || fail 'completed backup lifecycle status missing'
cmp -s "${BACKUP_DIR}/99-lnmp-security.ini" <(printf '%s\n' \
    '; Existing managed session protection' 'session.upload_progress.enabled=0') \
    || fail 'original security overlay was not backed up'

_repair_php_security_baseline > "${TEST_TMP}/second.out"
grep -Fq 'already current' "${TEST_TMP}/second.out" || fail 'idempotent status missing'
[[ "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" = 1 ]] \
    || fail 'idempotent run reloaded PHP-FPM'

sed 's/zend.exception_ignore_args=On/zend.exception_ignore_args=Off/' "$SECURITY_INI" \
    > "${TEST_TMP}/security-off.ini"
cp "${TEST_TMP}/security-off.ini" "$SECURITY_INI"
cp "$SECURITY_INI" "${TEST_TMP}/rollback.before"
export FAKE_RELOAD_FAIL_ONCE="${TEST_TMP}/fail-reload"
: > "$FAKE_RELOAD_FAIL_ONCE"
if _repair_php_security_baseline > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'failed PHP-FPM reload did not fail the baseline repair'
fi
cmp -s "${TEST_TMP}/rollback.before" "$SECURITY_INI" \
    || fail 'failed repair did not restore the security overlay'
ROLLBACK_DIR=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_DIR" && "$(cat "${ROLLBACK_DIR}/status")" = rolled-back ]] \
    || fail 'rollback lifecycle status missing'

printf 'security_php_privacy_test: PASS\n'
