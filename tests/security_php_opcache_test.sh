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
    [[ "$actual" = "$expected" ]] \
        || fail "${label}: expected '${expected}', got '${actual}'"
}

file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

# shellcheck source=/dev/null
source "${REPO_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/php.sh"
# shellcheck source=/dev/null
source "${REPO_DIR}/lib/security_repair.sh"
assert_eq 'Usage: lnmp security php-opcache' \
    "$(bash "${REPO_DIR}/tools/security.sh" php-opcache --help)" \
    'public OPcache command routing'

assert_eq '128 16 10000' "$(_php_opcache_profile 1024)" '1 GiB profile'
assert_eq '192 32 40000' "$(_php_opcache_profile 1025)" '2 GiB lower boundary'
assert_eq '192 32 40000' "$(_php_opcache_profile 2048)" '2 GiB profile'
assert_eq '256 32 40000' "$(_php_opcache_profile 2049)" '4 GiB lower boundary'
assert_eq '256 32 40000' "$(_php_opcache_profile 4096)" '4 GiB profile'
assert_eq '512 64 100000' "$(_php_opcache_profile 4097)" 'large profile'
if _php_opcache_profile 0 >/dev/null 2>&1; then
    fail 'zero RAM profile was accepted'
fi

PHP_SCAN_DIR="${TEST_TMP}/php.d"
OPCACHE_INI="${PHP_SCAN_DIR}/opcache.ini"
FAKE_BIN="${TEST_TMP}/bin"
BACKUP_ROOT="${TEST_TMP}/backups"
mkdir -p "$PHP_SCAN_DIR" "$FAKE_BIN" "$BACKUP_ROOT"
_render_php_opcache_config 1024 > "$OPCACHE_INI"
chmod 0600 "$OPCACHE_INI"

cat > "${FAKE_BIN}/php" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

ini_value() {
    awk -F= -v wanted="$1" '
        {
            key = $1
            value = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            if (key == wanted) {
                print value
                exit
            }
        }
    ' "$LNMP_PHP_OPCACHE_INI"
}

[[ "${1:-}" = -r ]] || exit 90
if [[ "${2:-}" == *PHP_CONFIG_FILE_SCAN_DIR* ]]; then
    printf '%s' "$FAKE_PHP_SCAN_DIR"
    exit 0
fi
[[ "${2:-}" == *opcache_get_status* && "${3:-}" = -- ]] || exit 91
[[ "${4:-}" = 1 && "${5:-}" = 0 ]] || exit 92
[[ "$(ini_value opcache.enable)" = "${4:-}" ]]
[[ "$(ini_value opcache.enable_cli)" = "${5:-}" ]]
[[ "$(ini_value opcache.memory_consumption)" = "${6:-}" ]]
[[ "$(ini_value opcache.interned_strings_buffer)" = "${7:-}" ]]
[[ "$(ini_value opcache.max_accelerated_files)" = "${8:-}" ]]
[[ "$(ini_value opcache.validate_timestamps)" = "${9:-}" ]]
[[ "$(ini_value opcache.revalidate_freq)" = "${10:-}" ]]
[[ "$(ini_value opcache.save_comments)" = "${11:-}" ]]
[[ "$(ini_value opcache.jit)" = "${12:-}" ]]
[[ "$(ini_value opcache.jit_buffer_size)" = "${13:-}" ]]
[[ "$(ini_value zend_extension)" = opcache.so ]]
EOF

cat > "${FAKE_BIN}/php-fpm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

ini_value() {
    awk -F= -v wanted="$1" '
        {
            key = $1
            value = substr($0, index($0, "=") + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            if (key == wanted) {
                print value
                exit
            }
        }
    ' "$LNMP_PHP_OPCACHE_INI"
}

case "${1:-}" in
    -t)
        [[ ! -e "${FAKE_FPM_TEST_FAIL:-/nonexistent}" ]]
        ;;
    -i)
        printf 'opcache.enable => On => On\n'
        printf 'opcache.memory_consumption => %s => %s\n' \
            "$(ini_value opcache.memory_consumption)" "$(ini_value opcache.memory_consumption)"
        printf 'opcache.interned_strings_buffer => %s => %s\n' \
            "$(ini_value opcache.interned_strings_buffer)" "$(ini_value opcache.interned_strings_buffer)"
        printf 'opcache.max_accelerated_files => %s => %s\n' \
            "$(ini_value opcache.max_accelerated_files)" "$(ini_value opcache.max_accelerated_files)"
        printf 'opcache.validate_timestamps => On => On\n'
        printf 'opcache.revalidate_freq => %s => %s\n' \
            "$(ini_value opcache.revalidate_freq)" "$(ini_value opcache.revalidate_freq)"
        printf 'opcache.save_comments => On => On\n'
        printf 'opcache.jit => %s => %s\n' \
            "$(ini_value opcache.jit)" "$(ini_value opcache.jit)"
        printf 'opcache.jit_buffer_size => %s => %s\n' \
            "$(ini_value opcache.jit_buffer_size)" "$(ini_value opcache.jit_buffer_size)"
        ;;
    *) exit 93 ;;
esac
EOF

cat > "${FAKE_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
    is-active) exit 0 ;;
    reload)
        printf 'reload %s\n' "${2:-}" >> "$FAKE_SYSTEMCTL_LOG"
        if [[ -e "${FAKE_RELOAD_FAIL_ONCE:-/nonexistent}" ]]; then
            rm -f "$FAKE_RELOAD_FAIL_ONCE"
            exit 1
        fi
        ;;
    *) exit 94 ;;
esac
EOF
chmod +x "${FAKE_BIN}/php" "${FAKE_BIN}/php-fpm" "${FAKE_BIN}/systemctl"

export FAKE_PHP_SCAN_DIR="$PHP_SCAN_DIR"
export FAKE_SYSTEMCTL_LOG="${TEST_TMP}/systemctl.log"
export LNMP_PHP_BIN="${FAKE_BIN}/php"
export LNMP_PHP_FPM_BIN="${FAKE_BIN}/php-fpm"
export LNMP_SYSTEMCTL_BIN="${FAKE_BIN}/systemctl"
export LNMP_BACKUP_ROOT="$BACKUP_ROOT"
unset LNMP_PHP_OPCACHE_SCAN_DIR
export LNMP_PHP_OPCACHE_INI="$OPCACHE_INI"
LNMP_PHP_OPCACHE_OWNER="$(id -u)"
LNMP_PHP_OPCACHE_GROUP="$(id -g)"
export LNMP_PHP_OPCACHE_OWNER LNMP_PHP_OPCACHE_GROUP
export LNMP_OPCACHE_RAM_MB=2048

_repair_php_opcache > "${TEST_TMP}/first.out"
assert_eq 192 "$(awk -F= '$1 == "opcache.memory_consumption" {print $2}' "$OPCACHE_INI")" \
    'reconciled OPcache memory'
assert_eq 32 "$(awk -F= '$1 == "opcache.interned_strings_buffer" {print $2}' "$OPCACHE_INI")" \
    'reconciled interned strings'
assert_eq 40000 "$(awk -F= '$1 == "opcache.max_accelerated_files" {print $2}' "$OPCACHE_INI")" \
    'reconciled file capacity'
assert_eq 644 "$(file_mode "$OPCACHE_INI")" 'managed OPcache mode'
assert_eq 1 "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" 'first graceful reload count'
BACKUP_DIR=$(awk '/^Backup: / {print $2}' "${TEST_TMP}/first.out")
[[ -n "$BACKUP_DIR" ]] || fail 'completed repair did not report its backup'
assert_eq completed "$(<"${BACKUP_DIR}/status")" 'completed lifecycle status'
cmp -s "${BACKUP_DIR}/opcache.ini" <(_render_php_opcache_config 1024) \
    || fail 'original OPcache profile was not preserved'

_repair_php_opcache > "${TEST_TMP}/second.out"
grep -Fq 'already current' "${TEST_TMP}/second.out" \
    || fail 'idempotent OPcache status is missing'
assert_eq 1 "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" \
    'idempotent repair reloaded PHP-FPM'

printf 'opcache.memory_consumption=999\n' > "${PHP_SCAN_DIR}/operator.ini"
set +e
_repair_php_opcache > "${TEST_TMP}/conflict.out" 2> "${TEST_TMP}/conflict.err"
conflict_rc=$?
set -e
assert_eq "$EX_USAGE" "$conflict_rc" 'conflicting overlay return code'
grep -Fq "$PHP_SCAN_DIR/operator.ini" "${TEST_TMP}/conflict.err" \
    || fail 'conflicting overlay diagnostic did not name the file'
assert_eq 1 "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" \
    'conflict refusal reloaded PHP-FPM'
rm -f "${PHP_SCAN_DIR}/operator.ini"

_render_php_opcache_config 1024 > "$OPCACHE_INI"
cp "$OPCACHE_INI" "${TEST_TMP}/rollback.before"
export FAKE_RELOAD_FAIL_ONCE="${TEST_TMP}/fail-reload"
: > "$FAKE_RELOAD_FAIL_ONCE"
if _repair_php_opcache > "${TEST_TMP}/rollback.out" 2> "${TEST_TMP}/rollback.err"; then
    fail 'failed PHP-FPM reload did not fail OPcache repair'
fi
cmp -s "${TEST_TMP}/rollback.before" "$OPCACHE_INI" \
    || fail 'failed OPcache repair did not restore the original profile'
ROLLBACK_DIR=$(awk -F'Backup: ' '/Backup: / {print $2}' "${TEST_TMP}/rollback.err" | tail -n 1)
[[ -n "$ROLLBACK_DIR" ]] || fail 'rollback did not report its backup'
assert_eq rolled-back "$(<"${ROLLBACK_DIR}/status")" 'rollback lifecycle status'
assert_eq 3 "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" \
    'failed apply and successful rollback reload count'

mv "$OPCACHE_INI" "${TEST_TMP}/real-opcache.ini"
ln -s "${TEST_TMP}/real-opcache.ini" "$OPCACHE_INI"
if _repair_php_opcache > "${TEST_TMP}/symlink.out" 2> "${TEST_TMP}/symlink.err"; then
    fail 'symlinked managed OPcache file was accepted'
fi
grep -Fq 'regular, non-symlink' "${TEST_TMP}/symlink.err" \
    || fail 'symlink refusal diagnostic is missing'
assert_eq 3 "$(wc -l < "$FAKE_SYSTEMCTL_LOG" | tr -d ' ')" \
    'symlink refusal reloaded PHP-FPM'

printf 'security_php_opcache_test: PASS\n'
