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
    actual=$(grep -Fc -- "$pattern" "$file" || true)
    [[ "$actual" = "$expected" ]] || fail "$label count is $actual, expected $expected"
}

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/security_repair.sh"

CONF_DIR="${TEST_TMP}/nginx/conf"
BACKUP_ROOT="${TEST_TMP}/backups"
FAKE_BIN="${TEST_TMP}/bin"
TARGET="${CONF_DIR}/rewrite/wordpress.conf"
mkdir -p "${CONF_DIR}/rewrite" "$FAKE_BIN"

cat > "${FAKE_BIN}/nginx" <<'EOF'
#!/usr/bin/env bash
count=0
[[ ! -f "$FAKE_NGINX_COUNT" ]] || count=$(cat "$FAKE_NGINX_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FAKE_NGINX_COUNT"
if [[ ${FAKE_NGINX_FAIL_ON:-0} -eq $count ]]; then
    exit 1
fi
EOF

cat > "${FAKE_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    is-active) exit 0 ;;
    reload) printf 'reload %s\n' "${2:-}" >> "$FAKE_SYSTEMCTL_LOG" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "${FAKE_BIN}/nginx" "${FAKE_BIN}/systemctl"

export FAKE_NGINX_COUNT="${TEST_TMP}/nginx.count"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export LNMP_NGINX_CONF_DIR="$CONF_DIR"
export LNMP_NGINX_BIN="${FAKE_BIN}/nginx"
export LNMP_SYSTEMCTL_BIN="${FAKE_BIN}/systemctl"
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"

nginx_reload_wait() {
    local systemctl_bin="$1" service="${2:-nginx}"
    if [[ ${FAKE_RELOAD_SIGNAL:-0} = 1 ]]; then
        unset FAKE_RELOAD_SIGNAL
        kill -TERM "$BASHPID"
        return 1
    fi
    if [[ ${FAKE_RELOAD_CONCURRENT:-0} = 1 ]]; then
        unset FAKE_RELOAD_CONCURRENT
        printf '%s\n' '# concurrent operator change' > "$TARGET"
        return 1
    fi
    "$systemctl_bin" reload "$service"
}

cat > "$TARGET" <<'EOF'
# Operator-owned WordPress routing remains intact.
location ^~ /wp-content/plugins/ {
    try_files $uri =404;
}
location = /wp-content/plugins/example/readme.txt {
    return 200;
}
location / {
    try_files $uri $uri/ /index.php?$args;
}
EOF
cp "$TARGET" "${TEST_TMP}/legacy.before"

_repair_wordpress_hardening > "${TEST_TMP}/first.out"
assert_count 1 '# BEGIN LNMP WORDPRESS HARDENING' "$TARGET" 'managed block start'
assert_count 1 'if ($uri = /wp-content/plugins) { return 404; }' \
    "$TARGET" 'plugin path without slash'
assert_count 1 'if ($uri = /wp-content/plugins/) { return 404; }' \
    "$TARGET" 'plugin path with slash'
assert_count 1 'if ($uri ~* ^/wp-content/plugins/[^/]+/readme\.txt$) { return 404; }' \
    "$TARGET" 'plugin readme rule'
assert_count 1 'if ($uri ~* ^/wp-content/uploads/.*\.(php[0-9]*|phtml|phar|pht|phps)(/|$)) { return 404; }' \
    "$TARGET" 'uploads PHP rule'
grep -Fq '# Operator-owned WordPress routing remains intact.' "$TARGET" \
    || fail 'operator rewrite content was not preserved'
grep -Fq 'location ^~ /wp-content/plugins/' "$TARGET" \
    || fail 'operator high-priority plugin location was not preserved'
assert_count 1 'reload nginx' "$FAKE_SYSTEMCTL_LOG" 'successful reload'
trap -p EXIT | grep -Fq 'TEST_TMP' \
    || fail 'WordPress repair did not restore the caller EXIT trap'
FIRST_BACKUP=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$FIRST_BACKUP" ]] || fail 'successful repair did not report its backup'
cmp -s "${TEST_TMP}/legacy.before" "${FIRST_BACKUP}/wordpress.conf" \
    || fail 'backup does not preserve the original rewrite file'
[[ $(cat "${FIRST_BACKUP}/status") = completed ]] || fail 'successful repair status is not completed'

_repair_wordpress_hardening > "${TEST_TMP}/second.out"
assert_count 1 'reload nginx' "$FAKE_SYSTEMCTL_LOG" 'idempotent reload'
grep -Fq 'already current' "${TEST_TMP}/second.out" || fail 'idempotent status is missing'

# A host carrying the previous managed block (plugin rules only) must be
# upgraded in place: the old block is replaced, not duplicated, and operator
# content outside the markers is untouched.
cat > "$TARGET" <<'EOF'
# BEGIN LNMP WORDPRESS HARDENING
# Hide standard plugin discovery entry points without blocking public assets.
if ($uri = /wp-content/plugins) { return 404; }
if ($uri = /wp-content/plugins/) { return 404; }
if ($uri ~* ^/wp-content/plugins/[^/]+/readme\.txt$) { return 404; }
# END LNMP WORDPRESS HARDENING

# Operator-owned routing after the previous block.
location / {
    try_files $uri $uri/ /index.php?$args;
}
EOF
_repair_wordpress_hardening > "${TEST_TMP}/upgrade-prev-block.out"
assert_count 1 '# BEGIN LNMP WORDPRESS HARDENING' "$TARGET" 'upgraded block start'
assert_count 1 'if ($uri ~* ^/wp-content/uploads/.*\.(php[0-9]*|phtml|phar|pht|phps)(/|$)) { return 404; }' \
    "$TARGET" 'upgraded uploads PHP rule'
assert_count 1 '# Operator-owned routing after the previous block.' "$TARGET" \
    'operator content after upgraded block'
if grep -Fq 'already current' "${TEST_TMP}/upgrade-prev-block.out"; then
    fail 'previous managed block was reported as current'
fi
_repair_wordpress_hardening > "${TEST_TMP}/upgrade-prev-block.again"
grep -Fq 'already current' "${TEST_TMP}/upgrade-prev-block.again" \
    || fail 'upgraded block is not idempotent'
cp "${TEST_TMP}/legacy.before" "$TARGET"
_repair_wordpress_hardening > /dev/null

CANONICAL="${TEST_TMP}/canonical.conf"
_rewrite_wordpress_hardening_file "${REPO_DIR}/conf/rewrite/wordpress.conf" "$CANONICAL"
cmp -s "${REPO_DIR}/conf/rewrite/wordpress.conf" "$CANONICAL" \
    || fail 'fresh-install WordPress hardening differs from the repair output'

cat > "$TARGET" <<'EOF'
# BEGIN LNMP WORDPRESS HARDENING
if ($uri = /wp-content/plugins) { return 404; }
location / { try_files $uri /index.php?$args; }
EOF
cp "$TARGET" "${TEST_TMP}/malformed.before"
if _repair_wordpress_hardening > "${TEST_TMP}/malformed.out" 2> "${TEST_TMP}/malformed.err"; then
    fail 'unbalanced managed markers were accepted'
fi
cmp -s "${TEST_TMP}/malformed.before" "$TARGET" \
    || fail 'malformed-marker preflight changed the rewrite file'

cp "${TEST_TMP}/legacy.before" "$TARGET"
cp "$TARGET" "${TEST_TMP}/rollback.before"
current=$(cat "$FAKE_NGINX_COUNT")
export FAKE_NGINX_FAIL_ON=$((current + 2))
if _repair_wordpress_hardening > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'invalid post-change Nginx configuration was accepted'
fi
unset FAKE_NGINX_FAIL_ON
cmp -s "${TEST_TMP}/rollback.before" "$TARGET" \
    || fail 'failed WordPress hardening was not restored'
ROLLBACK_BACKUP=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_BACKUP" && $(cat "${ROLLBACK_BACKUP}/status") = rolled-back ]] \
    || fail 'rollback lifecycle evidence is missing'

cp "${TEST_TMP}/legacy.before" "$TARGET"
cp "$TARGET" "${TEST_TMP}/signal.before"
export FAKE_RELOAD_SIGNAL=1
set +e
( trap - EXIT; _repair_wordpress_hardening ) > "${TEST_TMP}/signal.out" 2> "${TEST_TMP}/signal.err"
signal_rc=$?
set -e
unset FAKE_RELOAD_SIGNAL
[[ $signal_rc -eq 143 ]] || fail "TERM-interrupted repair returned $signal_rc instead of 143"
cmp -s "${TEST_TMP}/signal.before" "$TARGET" \
    || fail 'TERM-interrupted WordPress hardening was not restored'
SIGNAL_BACKUP=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/signal.err" | tail -n 1)
[[ -n "$SIGNAL_BACKUP" && $(cat "${SIGNAL_BACKUP}/status") = rolled-back ]] \
    || fail 'TERM rollback lifecycle evidence is missing'

cp "${TEST_TMP}/legacy.before" "$TARGET"
export FAKE_RELOAD_CONCURRENT=1
if _repair_wordpress_hardening > "${TEST_TMP}/concurrent.out" \
        2> "${TEST_TMP}/concurrent.err"; then
    fail 'concurrent rewrite replacement was accepted during rollback'
fi
unset FAKE_RELOAD_CONCURRENT
grep -Fqx '# concurrent operator change' "$TARGET" \
    || fail 'concurrent operator rewrite was overwritten'
CONCURRENT_BACKUP=$(awk -F'Backup: ' '/Backup: / {print $2}' \
    "${TEST_TMP}/concurrent.err" | tail -n 1)
[[ -n "$CONCURRENT_BACKUP" \
    && $(cat "${CONCURRENT_BACKUP}/status") = rollback-failed ]] \
    || fail 'concurrent-change rollback failure evidence is missing'

cp "${TEST_TMP}/legacy.before" "$TARGET"
LOCK_FILE="${CONF_DIR}/rewrite/.lnmp-wordpress-hardening.lock"
rm -f "$LOCK_FILE"
ln -s "$TARGET" "$LOCK_FILE"
if _repair_wordpress_hardening > "${TEST_TMP}/lock-symlink.out" \
        2> "${TEST_TMP}/lock-symlink.err"; then
    fail 'symlinked transaction lock was accepted'
fi
cmp -s "${TEST_TMP}/legacy.before" "$TARGET" \
    || fail 'unsafe lock handling modified the rewrite file'
rm -f "$LOCK_FILE"

chmod 0777 "${CONF_DIR}/rewrite"
if _repair_wordpress_hardening > "${TEST_TMP}/unsafe-parent.out" \
        2> "${TEST_TMP}/unsafe-parent.err"; then
    fail 'group/world-writable rewrite directory was accepted'
fi
chmod 0755 "${CONF_DIR}/rewrite"
cmp -s "${TEST_TMP}/legacy.before" "$TARGET" \
    || fail 'unsafe parent-directory preflight modified the rewrite file'

chmod 0666 "$TARGET"
if _repair_wordpress_hardening > "${TEST_TMP}/unsafe-target.out" \
        2> "${TEST_TMP}/unsafe-target.err"; then
    fail 'group/world-writable WordPress rewrite was accepted'
fi
chmod 0644 "$TARGET"
cmp -s "${TEST_TMP}/legacy.before" "$TARGET" \
    || fail 'unsafe target-file preflight modified the rewrite'

UNSAFE_BACKUP_ROOT="${TEST_TMP}/unsafe-backups"
ln -s "$BACKUP_ROOT" "$UNSAFE_BACKUP_ROOT"
export LNMP_BACKUP_ROOT="$UNSAFE_BACKUP_ROOT"
if _repair_wordpress_hardening > "${TEST_TMP}/unsafe-backup.out" \
        2> "${TEST_TMP}/unsafe-backup.err"; then
    fail 'symlinked WordPress backup root was accepted'
fi
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"
rm -f "$UNSAFE_BACKUP_ROOT"
cmp -s "${TEST_TMP}/legacy.before" "$TARGET" \
    || fail 'unsafe backup-root preflight modified the rewrite'

rm -f "$TARGET"
ln -s "${TEST_TMP}/legacy.before" "$TARGET"
if _repair_wordpress_hardening > "${TEST_TMP}/symlink.out" 2> "${TEST_TMP}/symlink.err"; then
    fail 'symlinked WordPress rewrite configuration was accepted'
fi
cmp -s "${TEST_TMP}/legacy.before" "$TARGET" || fail 'symlink target was modified'

printf 'security_wordpress_test: PASS\n'
