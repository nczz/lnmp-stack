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
mkdir -p "$FAKE_BIN"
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
case "${1:-}" in
    is-active) [[ "${FAKE_SERVICE_INACTIVE:-0}" != 1 ]] ;;
    reload) [[ "${FAKE_RELOAD_FAIL:-0}" != 1 ]] ;;
    *) exit 0 ;;
esac
EOF
chmod +x "${FAKE_BIN}/nginx" "${FAKE_BIN}/systemctl"

SIGNAL_BIN="${TEST_TMP}/signal-bin"
mkdir -p "$SIGNAL_BIN"
cat > "${SIGNAL_BIN}/mv" <<'EOF'
#!/usr/bin/env bash
destination="${!#}"
/bin/mv "$@"
rc=$?
if (( rc == 0 )) && [[ -n "${FAKE_MV_SIGNAL:-}" \
        && "$destination" = "${FAKE_MV_SIGNAL_DEST:-}" \
        && ! -e "${FAKE_MV_SIGNAL_MARKER:-}" ]]; then
    : > "$FAKE_MV_SIGNAL_MARKER"
    kill "-${FAKE_MV_SIGNAL}" "$PPID"
fi
exit "$rc"
EOF
chmod +x "${SIGNAL_BIN}/mv"

export FAKE_NGINX_COUNT="${TEST_TMP}/nginx.count"
export FAKE_NGINX_LOG="${TEST_TMP}/nginx.log"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export LNMP_NGINX_BIN="${FAKE_BIN}/nginx"
export LNMP_SYSTEMCTL_BIN="${FAKE_BIN}/systemctl"
export NGINX_BIN="$LNMP_NGINX_BIN"
export SYSTEMCTL_BIN="$LNMP_SYSTEMCTL_BIN"
export LNMP_BACKUP_ROOT="${TEST_TMP}/backups"

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/vhost_security.sh"

for mode in managed api webhook observe unmanaged; do
    vhost_security_validate_mode "$mode" || fail "valid mode rejected: ${mode}"
done
set +e
vhost_security_validate_mode invalid >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'invalid mode exit code'

CONF_DIR="${TEST_TMP}/nginx/conf"
export LNMP_NGINX_CONF_DIR="$CONF_DIR"
export VHOST_SECURITY_DIR="${CONF_DIR}/security/vhost_modes.d"
mkdir -p "${CONF_DIR}/vhost"
cat > "${CONF_DIR}/nginx.conf" <<'EOF'
http {
    include security_headers.conf;
    include default_catch_all.conf;
    include vhost/*.conf;
}
EOF
cp "${CONF_DIR}/nginx.conf" "${TEST_TMP}/nginx.before"

_repair_vhost_security_modes > "${TEST_TMP}/repair.out"
assert_eq 1 "$(grep -Fc 'include security/vhost_security.conf;' "${CONF_DIR}/nginx.conf")" \
    'repair include count'
assert_line '    default managed;' "${CONF_DIR}/security/vhost_security.conf" 'default mode'
[[ -d "$VHOST_SECURITY_DIR" ]] || fail 'mode directory missing'
REPAIR_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/repair.out")
assert_line 'include security/enforcement.d/*.conf;' \
    "${CONF_DIR}/security/vhost_security.conf" 'enforcement include'
assert_line 'include security/edge.d/*.conf;' \
    "${CONF_DIR}/security/vhost_security.conf" 'edge include'
[[ -d "${CONF_DIR}/security/enforcement.d" ]] || fail 'enforcement directory missing'
[[ -d "${CONF_DIR}/security/edge.d" ]] || fail 'edge directory missing'
assert_eq completed "$(cat "${REPAIR_BACKUP}/status")" 'repair backup status'
assert_eq 1 "$(grep -Fc 'reload nginx' "$FAKE_SYSTEMCTL_LOG")" 'repair reload count'
# Pre-edge layouts remain valid for established per-vhost commands, while the
# explicit repair adds the optional edge include without rewriting vhosts.
grep -v 'security/edge\.d' "${CONF_DIR}/security/vhost_security.conf" \
    > "${TEST_TMP}/legacy-vhost-security.conf"
mv "${TEST_TMP}/legacy-vhost-security.conf" "${CONF_DIR}/security/vhost_security.conf"
rm -rf "${CONF_DIR}/security/edge.d"
vhost_security_is_ready || fail 'pre-edge vhost security layout became unavailable'
if vhost_security_edge_is_ready; then
    fail 'pre-edge layout unexpectedly passed Cloudflare edge readiness'
fi
_repair_vhost_security_modes > "${TEST_TMP}/repair-edge-upgrade.out"
assert_line 'include security/edge.d/*.conf;' \
    "${CONF_DIR}/security/vhost_security.conf" 'upgraded edge include'
[[ -d "${CONF_DIR}/security/edge.d" ]] || fail 'upgraded edge directory missing'

_repair_vhost_security_modes > "${TEST_TMP}/repair-idempotent.out"
grep -Fq 'already current' "${TEST_TMP}/repair-idempotent.out" || fail 'idempotent repair status missing'
assert_eq 2 "$(grep -Fc 'reload nginx' "$FAKE_SYSTEMCTL_LOG")" \
    'idempotent repair reload count'

cat > "${CONF_DIR}/security/vhost_security.conf" <<'EOF'
# map $host $lnmp_security_mode {
#     default managed;
#     include security/vhost_modes.d/*.conf;
# }
# include security/enforcement.d/*.conf;
# include security/edge.d/*.conf;
EOF
if vhost_security_is_ready; then
    fail 'commented selector markers passed readiness'
fi
_repair_vhost_security_modes > "${TEST_TMP}/repair-canonical.out"
assert_line '    default managed;' "${CONF_DIR}/security/vhost_security.conf" \
    'canonical map replacement'
assert_line '    include security/vhost_modes.d/*.conf;' \
    "${CONF_DIR}/security/vhost_security.conf" 'canonical mode include'
assert_line 'include security/enforcement.d/*.conf;' \
    "${CONF_DIR}/security/vhost_security.conf" 'canonical enforcement include'
assert_line 'include security/edge.d/*.conf;' \
    "${CONF_DIR}/security/vhost_security.conf" 'active edge include'
assert_eq 3 "$(grep -Fc 'reload nginx' "$FAKE_SYSTEMCTL_LOG")" \
    'canonical map replacement reload count'

# Canonical files with a missing required directory are repaired, not reported current.
rm -rf "${CONF_DIR}/security/enforcement.d"
_repair_vhost_security_modes > "${TEST_TMP}/repair-missing-directory.out"
[[ -d "${CONF_DIR}/security/enforcement.d" ]] || fail 'missing enforcement directory was not recreated'
assert_eq 4 "$(grep -Fc 'reload nginx' "$FAKE_SYSTEMCTL_LOG")" \
    'missing-directory repair reload count'

cat > "${CONF_DIR}/vhost/site.example.com.conf" <<'EOF'
server {
    listen 80;
    server_name
        site.example.com www.site.example.com;
}
server {
    listen 443 ssl;
    server_name alternate.site.example.com;
}
EOF
export VHOST_DIR="${CONF_DIR}/vhost"
env LNMP_ASSUME_YES=1 \
    bash "${REPO_DIR}/tools/vhost.sh" security site.example.com --mode api \
    > "${TEST_TMP}/mode.out"
assert_line 'site.example.com api;' "${VHOST_SECURITY_DIR}/site.example.com.conf" 'primary API mode'
assert_line 'www.site.example.com api;' "${VHOST_SECURITY_DIR}/site.example.com.conf" 'alias API mode'
assert_line 'alternate.site.example.com api;' "${VHOST_SECURITY_DIR}/site.example.com.conf" \
    'second server block API mode'
MODE_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/mode.out")
assert_eq completed "$(cat "${MODE_BACKUP}/status")" 'mode backup status'

set +e
env LNMP_ASSUME_YES=1 \
    bash "${REPO_DIR}/tools/vhost.sh" security site.example.com --mode invalid \
    > "${TEST_TMP}/invalid.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'CLI invalid mode exit code'
assert_line 'site.example.com api;' "${VHOST_SECURITY_DIR}/site.example.com.conf" 'invalid mode preservation'

# A failed post-change Nginx test restores the previous mode and reloads it.
current=$(cat "$FAKE_NGINX_COUNT")
export FAKE_NGINX_FAIL_ON=$((current + 2))
set +e
env LNMP_ASSUME_YES=1 \
    bash "${REPO_DIR}/tools/vhost.sh" security site.example.com --mode unmanaged \
    > "${TEST_TMP}/mode-rollback.out" 2> "${TEST_TMP}/mode-rollback.err"
rc=$?
set -e
unset FAKE_NGINX_FAIL_ON
[[ "$rc" -ne 0 ]] || fail 'mode update unexpectedly succeeded with invalid Nginx config'
assert_line 'site.example.com api;' "${VHOST_SECURITY_DIR}/site.example.com.conf" 'rolled-back mode'
ROLLBACK_BACKUP=$(find "$LNMP_BACKUP_ROOT" -type f -name status -exec grep -l '^rolled-back$' {} + | tail -n 1)
[[ -n "$ROLLBACK_BACKUP" ]] || fail 'rolled-back mode status missing'

# TERM after the policy rename restores the prior selector and verifies Nginx.
cp "${VHOST_SECURITY_DIR}/site.example.com.conf" "${TEST_TMP}/mode-signal.before"
MODE_SIGNAL_ROOT="${TEST_TMP}/mode-signal-backups"
set +e
env REPO_DIR="$REPO_DIR" PATH="${SIGNAL_BIN}:$PATH" \
    LNMP_BACKUP_ROOT="$MODE_SIGNAL_ROOT" \
    FAKE_MV_SIGNAL=TERM \
    FAKE_MV_SIGNAL_DEST="${VHOST_SECURITY_DIR}/site.example.com.conf" \
    FAKE_MV_SIGNAL_MARKER="${TEST_TMP}/mode-signal.marker" \
    bash -c '
        set -euo pipefail
        source "$REPO_DIR/lib/common.sh"
        source "$REPO_DIR/lib/vhost_security.sh"
        vhost_security_set site.example.com unmanaged
    ' > "${TEST_TMP}/mode-signal.out" 2> "${TEST_TMP}/mode-signal.err"
rc=$?
set -e
assert_eq 143 "$rc" 'TERM-interrupted mode update exit code'
cmp -s "${TEST_TMP}/mode-signal.before" "${VHOST_SECURITY_DIR}/site.example.com.conf" \
    || fail 'TERM-interrupted mode update was not restored'
MODE_SIGNAL_STATUS=$(find "$MODE_SIGNAL_ROOT" -type f -name status -print -quit)
[[ -n "$MODE_SIGNAL_STATUS" ]] || fail 'TERM-interrupted mode status missing'
assert_eq rolled-back "$(cat "$MODE_SIGNAL_STATUS")" 'TERM-interrupted mode status'

# INT after the alias-selector rename restores the protected policy snapshot.
SYNC_SIGNAL_BACKUP="${TEST_TMP}/sync-signal-backup"
cp "${VHOST_SECURITY_DIR}/site.example.com.conf" "${TEST_TMP}/sync-signal.before"
set +e
env REPO_DIR="$REPO_DIR" PATH="${SIGNAL_BIN}:$PATH" \
    FAKE_MV_SIGNAL=INT \
    FAKE_MV_SIGNAL_DEST="${VHOST_SECURITY_DIR}/site.example.com.conf" \
    FAKE_MV_SIGNAL_MARKER="${TEST_TMP}/sync-signal.marker" \
    bash -c '
        set -euo pipefail
        source "$REPO_DIR/lib/common.sh"
        source "$REPO_DIR/lib/vhost_security.sh"
        vhost_security_sync_names site.example.com "'"$SYNC_SIGNAL_BACKUP"'" \
            site.example.com interrupted.site.example.com
    ' > "${TEST_TMP}/sync-signal.out" 2> "${TEST_TMP}/sync-signal.err"
rc=$?
set -e
assert_eq 130 "$rc" 'INT-interrupted alias sync exit code'
cmp -s "${TEST_TMP}/sync-signal.before" "${VHOST_SECURITY_DIR}/site.example.com.conf" \
    || fail 'INT-interrupted alias sync was not restored'
assert_eq rolled-back "$(cat "${SYNC_SIGNAL_BACKUP}/vhost-security/status")" \
    'INT-interrupted alias sync status'

# Successful alias synchronization records its own completed transaction.
cat > "${VHOST_SECURITY_DIR}/sync.example.com.conf" <<'EOF'
sync.example.com managed;
EOF
SYNC_SUCCESS_BACKUP="${TEST_TMP}/sync-success-backup"
if ! vhost_security_sync_names sync.example.com "$SYNC_SUCCESS_BACKUP" \
        sync.example.com alias.sync.example.com; then
    fail 'alias synchronization transaction failed'
fi
assert_line 'alias.sync.example.com managed;' \
    "${VHOST_SECURITY_DIR}/sync.example.com.conf" 'synchronized alias'
assert_eq completed "$(cat "${SYNC_SUCCESS_BACKUP}/vhost-security/status")" \
    'alias synchronization status'
rm -f "${VHOST_SECURITY_DIR}/sync.example.com.conf"

# A failed rollback is distinguished from a successfully restored transaction.
ROLLBACK_FAILED_ROOT="${TEST_TMP}/mode-rollback-failed-backups"
set +e
env REPO_DIR="$REPO_DIR" LNMP_BACKUP_ROOT="$ROLLBACK_FAILED_ROOT" \
    FAKE_RELOAD_FAIL=1 \
    bash -c '
        set -euo pipefail
        source "$REPO_DIR/lib/common.sh"
        source "$REPO_DIR/lib/vhost_security.sh"
        vhost_security_set site.example.com unmanaged
    ' > "${TEST_TMP}/mode-rollback-failed.out" 2> "${TEST_TMP}/mode-rollback-failed.err"
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail 'mode update with failed reload unexpectedly succeeded'
ROLLBACK_FAILED_STATUS=$(find "$ROLLBACK_FAILED_ROOT" -type f -name status -print -quit)
[[ -n "$ROLLBACK_FAILED_STATUS" ]] || fail 'rollback-failed mode status missing'
assert_eq rollback-failed "$(cat "$ROLLBACK_FAILED_STATUS")" 'failed mode rollback status'
cmp -s "${TEST_TMP}/mode-signal.before" "${VHOST_SECURITY_DIR}/site.example.com.conf" \
    || fail 'failed health verification did not restore mode bytes'

REWRITE_DIR="${TEST_TMP}/rewrite"
WEBROOT_BASE="${TEST_TMP}/www"
export REWRITE_DIR WEBROOT_BASE
WEB_OWNER="$(id -u):$(id -g)"
export WEB_OWNER
mkdir -p "$REWRITE_DIR" "$WEBROOT_BASE"
: > "${REWRITE_DIR}/none.conf"
env LNMP_ASSUME_YES=1 \
    bash "${REPO_DIR}/tools/vhost.sh" add api.example.com \
    --domains 'www.api.example.com' --rewrite none --security-mode api \
    > "${TEST_TMP}/add.out"
assert_line 'api.example.com api;' "${VHOST_SECURITY_DIR}/api.example.com.conf" 'new API primary mode'
assert_line 'www.api.example.com api;' "${VHOST_SECURITY_DIR}/api.example.com.conf" 'new API alias mode'
grep -Fq 'server_name api.example.com www.api.example.com;' \
    "${VHOST_DIR}/api.example.com.conf" || fail 'new vhost aliases missing'

# Add is atomic across the vhost and policy files when Nginx rejects the result.
current=$(cat "$FAKE_NGINX_COUNT")
export FAKE_NGINX_FAIL_ON=$((current + 1))
set +e
env LNMP_ASSUME_YES=1 \
    bash "${REPO_DIR}/tools/vhost.sh" add rejected.example.com \
    --rewrite none --security-mode managed > "${TEST_TMP}/add-rollback.out" 2>&1
rc=$?
set -e
unset FAKE_NGINX_FAIL_ON
[[ "$rc" -ne 0 ]] || fail 'rejected vhost unexpectedly succeeded'
[[ ! -e "${VHOST_DIR}/rejected.example.com.conf" ]] || fail 'rejected vhost config remained'
[[ ! -e "${VHOST_SECURITY_DIR}/rejected.example.com.conf" ]] || fail 'rejected mode file remained'

env LNMP_ASSUME_YES=1 \
    bash "${REPO_DIR}/tools/vhost.sh" del api.example.com > "${TEST_TMP}/delete.out"
[[ ! -e "${VHOST_DIR}/api.example.com.conf" ]] || fail 'deleted vhost config remained'
[[ ! -e "${VHOST_SECURITY_DIR}/api.example.com.conf" ]] || fail 'deleted mode file remained'

# Existing installations remain unchanged until explicit migration. Ordinary
# vhost creation works, while an explicit policy fails with EX_UNAVAILABLE.
LEGACY_CONF="${TEST_TMP}/legacy/conf"
LEGACY_MODES="${LEGACY_CONF}/security/vhost_modes.d"
mkdir -p "${LEGACY_CONF}/vhost"
cat > "${LEGACY_CONF}/nginx.conf" <<'EOF'
http {
    include vhost/*.conf;
}
EOF
env LNMP_ASSUME_YES=1 LNMP_NGINX_CONF_DIR="$LEGACY_CONF" \
    VHOST_DIR="${LEGACY_CONF}/vhost" VHOST_SECURITY_DIR="$LEGACY_MODES" \
    WEBROOT_BASE="${TEST_TMP}/legacy/www" REWRITE_DIR="$REWRITE_DIR" \
    WEB_OWNER="$WEB_OWNER" NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    bash "${REPO_DIR}/tools/vhost.sh" add legacy.example.com --rewrite none \
    > "${TEST_TMP}/legacy-add.out"
[[ -f "${LEGACY_CONF}/vhost/legacy.example.com.conf" ]] || fail 'legacy-compatible add failed'
[[ ! -e "${LEGACY_MODES}/legacy.example.com.conf" ]] || fail 'unmigrated host received policy file'
set +e
env LNMP_ASSUME_YES=1 LNMP_NGINX_CONF_DIR="$LEGACY_CONF" \
    VHOST_DIR="${LEGACY_CONF}/vhost" VHOST_SECURITY_DIR="$LEGACY_MODES" \
    WEBROOT_BASE="${TEST_TMP}/legacy/www" REWRITE_DIR="$REWRITE_DIR" \
    WEB_OWNER="$WEB_OWNER" NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    bash "${REPO_DIR}/tools/vhost.sh" add explicit.example.com --rewrite none \
    --security-mode managed > "${TEST_TMP}/legacy-explicit.out" 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'unmigrated explicit mode exit code'
[[ ! -e "${LEGACY_CONF}/vhost/explicit.example.com.conf" ]] || fail 'explicit legacy vhost was written'

# Repair rollback restores nginx.conf and removes the newly created map.
ROLLBACK_CONF="${TEST_TMP}/repair-rollback/conf"
mkdir -p "$ROLLBACK_CONF"
cat > "${ROLLBACK_CONF}/nginx.conf" <<'EOF'
http {
    include vhost/*.conf;
}
EOF
cp "${ROLLBACK_CONF}/nginx.conf" "${TEST_TMP}/repair-rollback.before"
export LNMP_NGINX_CONF_DIR="$ROLLBACK_CONF"
export VHOST_SECURITY_DIR="${ROLLBACK_CONF}/security/vhost_modes.d"
current=$(cat "$FAKE_NGINX_COUNT")
export FAKE_NGINX_FAIL_ON=$((current + 2))
set +e
_repair_vhost_security_modes > "${TEST_TMP}/repair-rollback.out" 2> "${TEST_TMP}/repair-rollback.err"
rc=$?
set -e
unset FAKE_NGINX_FAIL_ON
[[ "$rc" -ne 0 ]] || fail 'repair unexpectedly succeeded with invalid Nginx config'
cmp -s "${TEST_TMP}/repair-rollback.before" "${ROLLBACK_CONF}/nginx.conf" \
    || fail 'repair rollback did not restore nginx.conf'
[[ ! -e "${ROLLBACK_CONF}/security/vhost_security.conf" ]] || fail 'repair rollback retained new map'

# TERM between the nginx.conf and selector-map renames restores both absence
# states, removes transaction-created directories, and verifies active Nginx.
SIGNAL_REPAIR_CONF="${TEST_TMP}/repair-signal/conf"
SIGNAL_REPAIR_ROOT="${TEST_TMP}/repair-signal/backups"
mkdir -p "$SIGNAL_REPAIR_CONF"
cat > "${SIGNAL_REPAIR_CONF}/nginx.conf" <<'EOF'
http {
    include vhost/*.conf;
}
EOF
cp "${SIGNAL_REPAIR_CONF}/nginx.conf" "${TEST_TMP}/repair-signal.before"
set +e
env REPO_DIR="$REPO_DIR" PATH="${SIGNAL_BIN}:$PATH" \
    LNMP_NGINX_CONF_DIR="$SIGNAL_REPAIR_CONF" \
    VHOST_SECURITY_DIR="${SIGNAL_REPAIR_CONF}/security/vhost_modes.d" \
    LNMP_BACKUP_ROOT="$SIGNAL_REPAIR_ROOT" \
    FAKE_MV_SIGNAL=TERM \
    FAKE_MV_SIGNAL_DEST="${SIGNAL_REPAIR_CONF}/nginx.conf" \
    FAKE_MV_SIGNAL_MARKER="${TEST_TMP}/repair-signal.marker" \
    bash -c '
        set -euo pipefail
        source "$REPO_DIR/lib/common.sh"
        source "$REPO_DIR/lib/vhost_security.sh"
        _repair_vhost_security_modes
    ' > "${TEST_TMP}/repair-signal.out" 2> "${TEST_TMP}/repair-signal.err"
rc=$?
set -e
assert_eq 143 "$rc" 'TERM-interrupted selector repair exit code'
cmp -s "${TEST_TMP}/repair-signal.before" "${SIGNAL_REPAIR_CONF}/nginx.conf" \
    || fail 'TERM-interrupted selector repair did not restore nginx.conf'
[[ ! -e "${SIGNAL_REPAIR_CONF}/security/vhost_security.conf" ]] \
    || fail 'TERM-interrupted selector repair retained its map'
[[ ! -e "${SIGNAL_REPAIR_CONF}/security" ]] \
    || fail 'TERM-interrupted selector repair retained created directories'
SIGNAL_REPAIR_STATUS=$(find "$SIGNAL_REPAIR_ROOT" -type f -name status -print -quit)
[[ -n "$SIGNAL_REPAIR_STATUS" ]] || fail 'TERM-interrupted selector repair status missing'
assert_eq rolled-back "$(cat "$SIGNAL_REPAIR_STATUS")" \
    'TERM-interrupted selector repair status'

echo 'vhost security behavior tests passed'
