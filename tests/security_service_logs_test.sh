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

LOG_DIR="${TEST_TMP}/wwwlogs"
ROTATE_DIR="${TEST_TMP}/logrotate.d"
ROTATE_DEST="${ROTATE_DIR}/lnmp"
ROTATE_CONF="${TEST_TMP}/logrotate.conf"
BACKUP_ROOT="${TEST_TMP}/backups"
FAKE_BIN="${TEST_TMP}/bin"
OLD_POLICY="${ROTATE_DIR}/lnmp-wwwlogs"
mkdir -p "$LOG_DIR" "$ROTATE_DIR" "$FAKE_BIN"
chmod 0777 "$LOG_DIR"
printf 'existing evidence\n' > "${LOG_DIR}/php_errors.log"
chmod 0666 "${LOG_DIR}/php_errors.log"
printf 'site access\n' > "${LOG_DIR}/site.example.log"
chmod 0644 "${LOG_DIR}/site.example.log"
printf 'include %s\n' "$ROTATE_DIR" > "$ROTATE_CONF"
cat > "$OLD_POLICY" <<EOF
# Existing single-purpose policy
${LOG_DIR}/*.log {
    daily
    rotate 14
    missingok
    postrotate
        true
    endscript
}
EOF
cat > "${FAKE_BIN}/logrotate" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOGROTATE_LOG"
[[ ! -e "${FAKE_LOGROTATE_FAIL:-/nonexistent}" ]]
EOF
chmod +x "${FAKE_BIN}/logrotate"

export LOG_FILE="${TEST_TMP}/test.log"
export FAKE_LOGROTATE_LOG="${TEST_TMP}/logrotate.log"
export LNMP_LOG_DIR="$LOG_DIR"
export LNMP_LOGROTATE_DIR="$ROTATE_DIR"
export LNMP_LOGROTATE_DEST="$ROTATE_DEST"
export LNMP_LOGROTATE_CONF="$ROTATE_CONF"
export LNMP_LOGROTATE_TEMPLATE="${REPO_DIR}/conf/logrotate/lnmp"
export LNMP_LOGROTATE_BIN="${FAKE_BIN}/logrotate"
TEST_UID="$(id -u)"
TEST_GID="$(id -g)"
export LNMP_LOG_DIR_OWNER="$TEST_UID"
export LNMP_LOG_OWNER="$TEST_UID"
export LNMP_LOG_GROUP="$TEST_GID"
export LNMP_LOGROTATE_OWNER="$TEST_UID"
export LNMP_LOGROTATE_GROUP="$TEST_GID"
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"
# shellcheck disable=SC2034
cur_dir="$REPO_DIR"

_repair_service_logs > "${TEST_TMP}/first.out"
[[ "$(file_mode "$LOG_DIR")" = 750 ]] || fail 'service log directory mode was not restricted'
for name in access_nginx error_nginx php-fpm php-fpm-slow php_errors php_mail site.example; do
    path="${LOG_DIR}/${name}.log"
    [[ -f "$path" ]] || fail "missing service log: ${name}.log"
    [[ "$(file_mode "$path")" = 640 ]] || fail "service log mode is not 0640: ${name}.log"
done
[[ "$(cat "${LOG_DIR}/php_errors.log")" = 'existing evidence' ]] \
    || fail 'existing service log content changed'
cmp -s "$LNMP_LOGROTATE_TEMPLATE" "$ROTATE_DEST" || fail '365-day policy was not installed'
[[ ! -e "$OLD_POLICY" ]] || fail 'single-purpose overlapping policy was not retired'
BACKUP_DIR=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$BACKUP_DIR" && "$(cat "${BACKUP_DIR}/status")" = completed ]] \
    || fail 'completed backup lifecycle status missing'
[[ -f "${BACKUP_DIR}/policy-1" ]] || fail 'retired policy was not backed up'
[[ -f "${BACKUP_DIR}/logrotate-debug.log" \
    && "$(file_mode "${BACKUP_DIR}/logrotate-debug.log")" = 600 ]] \
    || fail 'protected logrotate validation evidence missing'
[[ "$(wc -l < "$FAKE_LOGROTATE_LOG" | tr -d ' ')" = 1 ]] \
    || fail 'logrotate policy was not validated exactly once'

_repair_service_logs > "${TEST_TMP}/second.out"
grep -Fq 'already current' "${TEST_TMP}/second.out" || fail 'idempotent status missing'
[[ "$(wc -l < "$FAKE_LOGROTATE_LOG" | tr -d ' ')" = 1 ]] \
    || fail 'idempotent run revalidated an unchanged policy'

chmod 0666 "${LOG_DIR}/php_errors.log"
cp "${BACKUP_DIR}/policy-1" "$OLD_POLICY"
export FAKE_LOGROTATE_FAIL="${TEST_TMP}/fail-logrotate"
: > "$FAKE_LOGROTATE_FAIL"
if _repair_service_logs > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'invalid post-change logrotate configuration did not fail'
fi
[[ "$(file_mode "${LOG_DIR}/php_errors.log")" = 666 ]] \
    || fail 'failed migration did not restore service log metadata'
[[ -f "$OLD_POLICY" ]] || fail 'failed migration did not restore retired policy'
cmp -s "$LNMP_LOGROTATE_TEMPLATE" "$ROTATE_DEST" \
    || fail 'failed migration did not restore existing target policy'
ROLLBACK_DIR=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_DIR" && "$(cat "${ROLLBACK_DIR}/status")" = rolled-back ]] \
    || fail 'rollback lifecycle status missing'
unset FAKE_LOGROTATE_FAIL
rm -f "$OLD_POLICY"
chmod 0640 "${LOG_DIR}/php_errors.log"

cat > "$OLD_POLICY" <<EOF
${LOG_DIR}/*.log {
    daily
}
/var/log/unrelated.log {
    weekly
}
EOF
cp "${LOG_DIR}/php_errors.log" "${TEST_TMP}/preflight.before"
if _repair_service_logs > "${TEST_TMP}/preflight.out" 2> "${TEST_TMP}/preflight.err"; then
    fail 'multi-purpose overlapping policy was accepted'
fi
cmp -s "${TEST_TMP}/preflight.before" "${LOG_DIR}/php_errors.log" \
    || fail 'preflight rejection changed a service log'
grep -Fq 'also manages other assets' "${TEST_TMP}/preflight.err" \
    || fail 'preflight rejection reason missing'

printf 'security_service_logs_test: PASS\n'
