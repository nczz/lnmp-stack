#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

export LOG_FILE="${TEST_TMP}/test.log"
export FAIL2BAN_ETC_DIR="${TEST_TMP}/etc/fail2ban"
export FAIL2BAN_BACKUP_ROOT="${TEST_TMP}/backups"
export FAIL2BAN_CLIENT_BIN="${TEST_TMP}/bin/fail2ban-client"
export FAIL2BAN_SYSTEMCTL="${TEST_TMP}/bin/systemctl"
export FAIL2BAN_FILTER_SOURCE="${REPO_DIR}/conf/fail2ban/filter.d/mxp-wordpress-direct-file.conf"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export FAKE_FAIL2BAN_CLIENT_LOG="${TEST_TMP}/fail2ban-client.log"
mkdir -p "${TEST_TMP}/bin" "${FAIL2BAN_ETC_DIR}/jail.d" "${FAIL2BAN_ETC_DIR}/filter.d"
printf 'event log\n' > "${TEST_TMP}/mxp.log"
cat > "$FAIL2BAN_CLIENT_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_FAIL2BAN_CLIENT_LOG"
[[ "${FAIL2BAN_VALIDATE_FAIL:-0}" != 1 ]]
EOF
cat > "$FAIL2BAN_SYSTEMCTL" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SYSTEMCTL_LOG"
exit 0
EOF
chmod +x "$FAIL2BAN_CLIENT_BIN" "$FAIL2BAN_SYSTEMCTL"

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/fail2ban.sh"

fail2ban_reconcile "${TEST_TMP}/mxp.log" > "${TEST_TMP}/first.out"
grep -Fqx 'enabled = true' "${FAIL2BAN_ETC_DIR}/jail.d/lnmp-mxp-wordpress.local" \
    || fail 'managed MDT jail was not enabled'
grep -Fqx "logpath = ${TEST_TMP}/mxp.log" "${FAIL2BAN_ETC_DIR}/jail.d/lnmp-mxp-wordpress.local" \
    || fail 'managed MDT jail did not use the selected log'
grep -Fqx 'logtimezone = UTC' "${FAIL2BAN_ETC_DIR}/jail.d/lnmp-mxp-wordpress.local" \
    || fail 'managed MDT jail did not parse canonical timestamps as UTC'
cmp -s "$FAIL2BAN_FILTER_SOURCE" "${FAIL2BAN_ETC_DIR}/filter.d/mxp-wordpress-direct-file.conf" \
    || fail 'managed MXP_F2B_V1 filter differs from its source'
BACKUP_DIR=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$BACKUP_DIR" && "$(cat "${BACKUP_DIR}/status")" = completed ]] \
    || fail 'completed backup lifecycle status missing'

grep -Fq 'enable fail2ban' "$FAKE_SYSTEMCTL_LOG" || fail 'service was not enabled'
grep -Fq 'restart fail2ban' "$FAKE_SYSTEMCTL_LOG" || fail 'service was not restarted'
fail2ban_reconcile "${TEST_TMP}/mxp.log" > "${TEST_TMP}/second.out"
grep -Fq 'already current' "${TEST_TMP}/second.out" || fail 'idempotent result missing'
[[ "$(wc -l < "$FAKE_FAIL2BAN_CLIENT_LOG" | tr -d ' ')" = 2 ]] \
    || fail 'idempotent reconciliation did not validate the complete configuration'

fail2ban_reconcile '' > "${TEST_TMP}/disable.out"
[[ ! -e "${FAIL2BAN_ETC_DIR}/jail.d/lnmp-mxp-wordpress.local" ]] \
    || fail 'empty desired state did not remove the managed MDT jail'
[[ ! -e "${FAIL2BAN_ETC_DIR}/filter.d/mxp-wordpress-direct-file.conf" ]] \
    || fail 'empty desired state did not remove the managed MDT filter'

printf 'operator override\n' > "${FAIL2BAN_ETC_DIR}/jail.d/lnmp.local"
printf 'changed filter\n' > "${TEST_TMP}/changed-filter"
export FAIL2BAN_FILTER_SOURCE="${TEST_TMP}/changed-filter"
export FAIL2BAN_VALIDATE_FAIL=1
if fail2ban_reconcile "${TEST_TMP}/mxp.log" > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'invalid Fail2ban configuration did not fail'
fi
[[ "$(cat "${FAIL2BAN_ETC_DIR}/jail.d/lnmp.local")" = 'operator override' ]] \
    || fail 'failed validation did not restore the previous managed file'
ROLLBACK_DIR=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_DIR" && "$(cat "${ROLLBACK_DIR}/status")" = rolled-back ]] \
    || fail 'rollback lifecycle status missing'

printf 'security_fail2ban_test: PASS\n'
