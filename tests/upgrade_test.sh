#!/usr/bin/env bash
# shellcheck disable=SC2034  # This integration test intentionally configures globals consumed by sourced libraries.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

source "${REPO_DIR}/versions.conf"
source "${REPO_DIR}/lnmp.conf"
source "${REPO_DIR}/lib/common.sh"
source "${REPO_DIR}/lib/upgrade.sh"
source "${REPO_DIR}/lib/extensions.sh"
source "${REPO_DIR}/lib/php.sh"
source "${REPO_DIR}/lib/detect.sh"

LOG_FILE="${TEST_TMP}/upgrade.log"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    [[ "$actual" = "$expected" ]] || fail "${label}: expected '${expected}', got '${actual}'"
}

MYSQL_VERSION_PREFIX="${TEST_TMP}/mysql-version"
mkdir -p "${MYSQL_VERSION_PREFIX}/bin" "${MYSQL_VERSION_PREFIX}/docs"
cat > "${MYSQL_VERSION_PREFIX}/bin/mysql" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'mysql  Ver 8.4.13 for Linux on x86_64 (MySQL Community Server - GPL)'
EOF
chmod +x "${MYSQL_VERSION_PREFIX}/bin/mysql"
printf '%s\n' 'MySQL source 8.4.13.1' > "${MYSQL_VERSION_PREFIX}/docs/INFO_SRC"
assert_eq 8.4.13.1 "$(_upgrade_mysql_runtime_version "$MYSQL_VERSION_PREFIX")" \
    'MySQL security patch build metadata'
printf '%s\n' 'MySQL source 8.4.99.1' > "${MYSQL_VERSION_PREFIX}/docs/INFO_SRC"
assert_eq 8.4.13 "$(_upgrade_mysql_runtime_version "$MYSQL_VERSION_PREFIX")" \
    'MySQL unrelated build metadata refusal'
rm -f "${MYSQL_VERSION_PREFIX}/docs/INFO_SRC"
assert_eq 8.4.13 "$(_upgrade_mysql_runtime_version "$MYSQL_VERSION_PREFIX")" \
    'MySQL binary version fallback'
config_value() {
    local file="$1" wanted="$2" line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" = \;* || "$line" = \#* || "$line" != *=* ]] && continue
        key="${line%%=*}"
        key="${key%"${key##*[![:space:]]}"}"
        [[ "$key" = "$wanted" ]] || continue
        value="${line#*=}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        printf '%s' "$value"
        return 0
    done < "$file"
    return 1
}

mkdir -p "${TEST_TMP}/composer-probe-bin"
cat > "${TEST_TMP}/composer-probe-bin/timeout" <<'EOF'
#!/usr/bin/env bash
[[ "$1" = '--signal=TERM' && "$2" = '--kill-after=2s' && "$3" = '10s' ]] || exit 97
shift 3
[[ "${FAKE_TIMEOUT_RC:-0}" = 0 ]] || exit "$FAKE_TIMEOUT_RC"
exec "$@"
EOF
cat > "${TEST_TMP}/composer-probe-bin/php" <<'EOF'
#!/usr/bin/env bash
[[ "${COMPOSER_ALLOW_SUPERUSER:-}" = 1 ]] || exit 90
[[ ! -t 0 ]] || exit 91
if [[ -e /proc/self/fd/0 ]]; then
    [[ "$(readlink /proc/self/fd/0)" = /dev/null ]] || exit 92
fi
[[ "$#" -eq 4 && "$2" = '--version' && "$3" = '--no-ansi' && "$4" = '--no-interaction' ]] || exit 93
printf '%s\n' "$*" > "$COMPOSER_PROBE_ARGS_FILE"
printf 'Composer version 2.11.2 2026-11-12 15:42:17\n'
EOF
: > "${TEST_TMP}/composer-probe-bin/composer"
chmod +x "${TEST_TMP}/composer-probe-bin/"{timeout,php,composer}
export COMPOSER_PROBE_ARGS_FILE="${TEST_TMP}/composer-probe-args"
probe_path="${TEST_TMP}/composer-probe-bin:${PATH}"
timeout() {
    "${TEST_TMP}/composer-probe-bin/timeout" "$@"
}
unset FAKE_TIMEOUT_RC
assert_eq 2.11.2 \
    "$(COMPOSER_PHP_BIN="${TEST_TMP}/composer-probe-bin/php" \
        COMPOSER_BIN="${TEST_TMP}/composer-probe-bin/composer" \
        PATH="$probe_path" composer_version)" \
    'non-interactive Composer version probe'
assert_eq "${TEST_TMP}/composer-probe-bin/composer --version --no-ansi --no-interaction" \
    "$(cat "$COMPOSER_PROBE_ARGS_FILE")" 'Composer probe arguments'
set +e
export FAKE_TIMEOUT_RC=124
COMPOSER_PHP_BIN="${TEST_TMP}/composer-probe-bin/php" \
    COMPOSER_BIN="${TEST_TMP}/composer-probe-bin/composer" \
    PATH="$probe_path" composer_version \
    >/dev/null 2>"${TEST_TMP}/composer-timeout-error"
rc=$?
unset FAKE_TIMEOUT_RC
set -e
assert_eq 124 "$rc" 'Composer timeout exit code'
[[ "$(cat "${TEST_TMP}/composer-timeout-error")" = *'timed out after 10 seconds'* ]] \
    || fail 'Composer timeout must provide an actionable diagnostic'
unset COMPOSER_PROBE_ARGS_FILE
unset -f timeout
SNAPSHOT_ROOT="${TEST_TMP}/private-snapshot"
mkdir -p "$SNAPSHOT_ROOT"
printf 'private credential\n' > "${SNAPSHOT_ROOT}/source"
chmod 0600 "${SNAPSHOT_ROOT}/source"
snapshot_private_file credential "${SNAPSHOT_ROOT}/source" "${SNAPSHOT_ROOT}/snapshot"
assert_eq 'private credential' "$(<"${SNAPSHOT_ROOT}/snapshot")" \
    'private snapshot content'
snapshot_mode=$(stat -c '%a' "${SNAPSHOT_ROOT}/snapshot" 2>/dev/null \
    || stat -f '%Lp' "${SNAPSHOT_ROOT}/snapshot")
assert_eq 600 "$snapshot_mode" 'private snapshot mode'
assert_snapshot_rejected() {
    local source="$1" destination="$2" label="$3" rc
    set +e
    snapshot_private_file credential "$source" "$destination" \
        2>"${SNAPSHOT_ROOT}/snapshot-error"
    rc=$?
    set -e
    assert_eq "$EX_USAGE" "$rc" "${label} return code"
    assert_eq "Cannot create protected credential snapshot: ${destination}" \
        "$(<"${SNAPSHOT_ROOT}/snapshot-error")" "${label} diagnostic"
}

ln -s "${SNAPSHOT_ROOT}/source" "${SNAPSHOT_ROOT}/source-link"
assert_snapshot_rejected "${SNAPSHOT_ROOT}/source-link" \
    "${SNAPSHOT_ROOT}/symlink-snapshot" 'symlink source rejection'
chmod 0640 "${SNAPSHOT_ROOT}/source"
assert_snapshot_rejected "${SNAPSHOT_ROOT}/source" \
    "${SNAPSHOT_ROOT}/permissive-snapshot" 'permissive source rejection'
chmod 0600 "${SNAPSHOT_ROOT}/source"
printf 'preserve destination\n' > "${SNAPSHOT_ROOT}/existing"
assert_snapshot_rejected "${SNAPSHOT_ROOT}/source" \
    "${SNAPSHOT_ROOT}/existing" 'exclusive destination rejection'
assert_eq 'preserve destination' "$(<"${SNAPSHOT_ROOT}/existing")" \
    'exclusive snapshot destination preservation'

printf 'public certificate\n' > "${SNAPSHOT_ROOT}/owned-source"
chmod 0644 "${SNAPSHOT_ROOT}/owned-source"
snapshot_owned_file certificate "${SNAPSHOT_ROOT}/owned-source" \
    "${SNAPSHOT_ROOT}/owned-snapshot"
assert_eq 'public certificate' "$(<"${SNAPSHOT_ROOT}/owned-snapshot")" \
    'owned snapshot content'
snapshot_mode=$(stat -c '%a' "${SNAPSHOT_ROOT}/owned-snapshot" 2>/dev/null \
    || stat -f '%Lp' "${SNAPSHOT_ROOT}/owned-snapshot")
assert_eq 600 "$snapshot_mode" 'owned snapshot mode'
assert_owned_snapshot_rejected() {
    local source="$1" destination="$2" label="$3" rc
    set +e
    snapshot_owned_file certificate "$source" "$destination" \
        2>"${SNAPSHOT_ROOT}/owned-snapshot-error"
    rc=$?
    set -e
    assert_eq "$EX_USAGE" "$rc" "${label} return code"
    assert_eq "Cannot create protected certificate snapshot: ${destination}" \
        "$(<"${SNAPSHOT_ROOT}/owned-snapshot-error")" "${label} diagnostic"
}

ln -s "${SNAPSHOT_ROOT}/owned-source" "${SNAPSHOT_ROOT}/owned-source-link"
assert_owned_snapshot_rejected "${SNAPSHOT_ROOT}/owned-source-link" \
    "${SNAPSHOT_ROOT}/owned-symlink-snapshot" 'owned symlink source rejection'
chmod 0620 "${SNAPSHOT_ROOT}/owned-source"
assert_owned_snapshot_rejected "${SNAPSHOT_ROOT}/owned-source" \
    "${SNAPSHOT_ROOT}/group-writable-snapshot" 'group-writable source rejection'
chmod 0602 "${SNAPSHOT_ROOT}/owned-source"
assert_owned_snapshot_rejected "${SNAPSHOT_ROOT}/owned-source" \
    "${SNAPSHOT_ROOT}/other-writable-snapshot" 'other-writable source rejection'
chmod 0644 "${SNAPSHOT_ROOT}/owned-source"
printf 'preserve owned destination\n' > "${SNAPSHOT_ROOT}/owned-existing"
assert_owned_snapshot_rejected "${SNAPSHOT_ROOT}/owned-source" \
    "${SNAPSHOT_ROOT}/owned-existing" 'exclusive owned destination rejection'
assert_eq 'preserve owned destination' "$(<"${SNAPSHOT_ROOT}/owned-existing")" \
    'exclusive owned snapshot destination preservation'
if [[ "$(id -u)" -eq 0 ]]; then
    printf 'foreign owned certificate\n' > "${SNAPSHOT_ROOT}/foreign-owned-source"
    chmod 0644 "${SNAPSHOT_ROOT}/foreign-owned-source"
    chown 65534:65534 "${SNAPSHOT_ROOT}/foreign-owned-source"
    assert_owned_snapshot_rejected "${SNAPSHOT_ROOT}/foreign-owned-source" \
        "${SNAPSHOT_ROOT}/foreign-owned-snapshot" 'foreign-owned source rejection'
fi

DOWNLOAD_ROOT="${TEST_TMP}/download-retry"
mkdir -p "${DOWNLOAD_ROOT}/operator-checkout"
chmod 0777 "${DOWNLOAD_ROOT}/operator-checkout"
mkdir -p "${DOWNLOAD_ROOT}/src"
chmod 0755 "${DOWNLOAD_ROOT}/src"
printf '0\n' > "${DOWNLOAD_ROOT}/attempts"
: > "${DOWNLOAD_ROOT}/delays"
: > "${DOWNLOAD_ROOT}/continuations"
: > "${DOWNLOAD_ROOT}/headers"
: > "${DOWNLOAD_ROOT}/outputs"
printf 'legacy target\n' > "${DOWNLOAD_ROOT}/legacy-target"
ln -s "${DOWNLOAD_ROOT}/legacy-target" \
    "${DOWNLOAD_ROOT}/src/retry-artifact.tgz.part"
(
    cur_dir="${DOWNLOAD_ROOT}/operator-checkout"
    LNMP_SOURCE_CACHE_ROOT="${DOWNLOAD_ROOT}/src"
    LOG_FILE="${DOWNLOAD_ROOT}/download.log"
    wget() {
        local output='' count continued=0
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -O)
                    output="$2"
                    shift 2
                    ;;
                --continue)
                    continued=1
                    shift
                    ;;
                --header=*)
                    [[ -s "${DOWNLOAD_ROOT}/headers" ]] \
                        || printf '%s\n' "${1#--header=}" > "${DOWNLOAD_ROOT}/headers"
                    shift
                    ;;
                *) shift ;;
            esac
        done
        (( continued == 1 )) || return 96
        printf '%s\n' "$continued" >> "${DOWNLOAD_ROOT}/continuations"
        printf '%s\n' "$output" >> "${DOWNLOAD_ROOT}/outputs"
        count=$(<"${DOWNLOAD_ROOT}/attempts")
        ((count += 1))
        printf '%s\n' "$count" > "${DOWNLOAD_ROOT}/attempts"
        if (( count == 1 )); then
            [[ ! -e "${DOWNLOAD_ROOT}/src/retry-artifact.tgz" ]] || return 94
            printf 'veri' > "$output"
            return 1
        fi
        [[ "$(<"$output")" = veri ]] || return 95
        [[ ! -e "${DOWNLOAD_ROOT}/src/retry-artifact.tgz" ]] || return 94
        printf 'fied\n' >> "$output"
    }
    sleep() { printf '%s\n' "$1" >> "${DOWNLOAD_ROOT}/delays"; }
    verify_sha256() { [[ -f "$1" && "$(<"$1")" = verified ]]; }
    download_src Retry https://example.invalid/retry-artifact.tgz \
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        application/vnd.github.patch >/dev/null
)
assert_eq 2 "$(<"${DOWNLOAD_ROOT}/attempts")" 'bounded resumed download retries'
assert_eq '5' "$(<"${DOWNLOAD_ROOT}/delays")" 'download retry backoff'
assert_eq $'1\n1' "$(<"${DOWNLOAD_ROOT}/continuations")" \
    'every download attempt enables continuation'
assert_eq verified "$(<"${DOWNLOAD_ROOT}/src/retry-artifact.tgz")" \
    'verified retry artifact activation'
assert_eq 'legacy target' "$(<"${DOWNLOAD_ROOT}/legacy-target")" \
    'legacy partial symlink target preservation'
[[ -L "${DOWNLOAD_ROOT}/src/retry-artifact.tgz.part" ]] \
    || fail 'legacy predictable partial must remain untouched'
assert_eq 1 "$(sort -u "${DOWNLOAD_ROOT}/outputs" | wc -l | tr -d ' ')" \
    'all retries reuse one unpredictable partial'
partial_path=$(<"${DOWNLOAD_ROOT}/outputs")
[[ "$partial_path" != "${DOWNLOAD_ROOT}/src/retry-artifact.tgz.part" ]] \
    || fail 'download must not use a predictable partial path'
if find "${DOWNLOAD_ROOT}/src" -type f -name '*.part.*' | grep -q .; then
    fail 'download temporary files must be cleaned after success and failure'
fi
assert_eq 'Accept: application/vnd.github.patch' \
    "$(<"${DOWNLOAD_ROOT}/headers")" 'download Accept media type'

CHECKSUM_ROOT="${TEST_TMP}/download-checksum-reset"
mkdir -p "${CHECKSUM_ROOT}/src"
printf '0\n' > "${CHECKSUM_ROOT}/attempts"
(
    LNMP_SOURCE_CACHE_ROOT="${CHECKSUM_ROOT}/src"
    LOG_FILE="${CHECKSUM_ROOT}/download.log"
    wget() {
        local output='' count
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -O) output="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        count=$(<"${CHECKSUM_ROOT}/attempts")
        ((count += 1))
        printf '%s\n' "$count" > "${CHECKSUM_ROOT}/attempts"
        if (( count == 1 )); then
            printf 'complete-but-wrong\n' > "$output"
        else
            [[ ! -s "$output" ]] || return 97
            printf 'corrected\n' > "$output"
        fi
    }
    sleep() { :; }
    verify_sha256() { [[ "$(<"$1")" = corrected ]]; }
    download_src Reset https://example.invalid/checksum-reset.tgz \
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
        >/dev/null
)
assert_eq 2 "$(<"${CHECKSUM_ROOT}/attempts")" \
    'checksum mismatch must restart the same unpredictable partial'
assert_eq corrected "$(<"${CHECKSUM_ROOT}/src/checksum-reset.tgz")" \
    'checksum-reset download activation'

for unsafe_kind in \
    symlink-parent writable-parent symlink-cache writable-cache \
    symlink-destination writable-destination
do
    unsafe_root="${TEST_TMP}/${unsafe_kind}"
    mkdir -p "$unsafe_root"
    unsafe_cache_root="${unsafe_root}/src"
    case "$unsafe_kind" in
        symlink-parent)
            mkdir "${unsafe_root}/actual-parent"
            mkdir "${unsafe_root}/actual-parent/src"
            ln -s "${unsafe_root}/actual-parent" "${unsafe_root}/parent"
            unsafe_cache_root="${unsafe_root}/parent/src"
            ;;
        writable-parent)
            mkdir "${unsafe_root}/parent"
            mkdir "${unsafe_root}/parent/src"
            chmod 0777 "${unsafe_root}/parent"
            unsafe_cache_root="${unsafe_root}/parent/src"
            ;;
        symlink-cache)
            mkdir "${unsafe_root}/actual-src"
            ln -s "${unsafe_root}/actual-src" "${unsafe_root}/src"
            ;;
        writable-cache)
            mkdir "${unsafe_root}/src"
            chmod 0777 "${unsafe_root}/src"
            ;;
        symlink-destination)
            mkdir "${unsafe_root}/src"
            printf 'do not clobber\n' > "${unsafe_root}/target"
            ln -s "${unsafe_root}/target" "${unsafe_root}/src/artifact.tgz"
            ;;
        writable-destination)
            mkdir "${unsafe_root}/src"
            printf 'untrusted cache\n' > "${unsafe_root}/src/artifact.tgz"
            chmod 0666 "${unsafe_root}/src/artifact.tgz"
            ;;
    esac
    : > "${unsafe_root}/wget-called"
    if (
        LNMP_SOURCE_CACHE_ROOT="$unsafe_cache_root"
        LOG_FILE="${unsafe_root}/download.log"
        wget() {
            printf 'called\n' > "${unsafe_root}/wget-called"
            return 1
        }
        sleep() { :; }
        download_src Unsafe https://example.invalid/artifact.tgz \
            aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    ) >/dev/null 2>&1; then
        fail "${unsafe_kind} must be rejected"
    fi
    [[ ! -s "${unsafe_root}/wget-called" ]] \
        || fail "${unsafe_kind} must be rejected before download"
    if [[ "$unsafe_kind" = symlink-destination ]]; then
        assert_eq 'do not clobber' "$(<"${unsafe_root}/target")" \
            'unsafe cached destination target preservation'
    fi
done

PHP_CONFIG_DEST_DIR="${TEST_TMP}/rendered-php"
PHP_CONFIG_PHP_BIN="${TEST_TMP}/missing-php"
PHP_MEMORY_LIMIT=256M
PHP_FPM_MAX_CHILDREN=29
PHP_FPM_START_SERVERS=7
PHP_FPM_MIN_SPARE=7
PHP_FPM_MAX_SPARE=14
RAM_MB=4096
_deploy_php_conf
_deploy_phpfpm_conf
config_value "${PHP_CONFIG_DEST_DIR}/php.ini" disable_functions >/dev/null \
    || fail 'generated php.ini must explicitly keep CLI disable_functions empty'
assert_eq '' "$(config_value "${PHP_CONFIG_DEST_DIR}/php.ini" disable_functions)" \
    'WP-CLI function availability'
assert_eq Off "$(config_value "${PHP_CONFIG_DEST_DIR}/php.ini" enable_dl)" \
    'runtime extension loading disabled'
assert_eq "$PHP_FPM_DISABLE_FUNCTIONS" \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php-fpm.conf" 'php_admin_value[disable_functions]')" \
    'balanced web process denylist'
assert_eq 29 "$(config_value "${PHP_CONFIG_DEST_DIR}/php-fpm.conf" pm.max_children)" \
    'FPM tuning render'
assert_eq 256 \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php.d/opcache.ini" opcache.memory_consumption)" \
    '4 GiB OPcache memory profile'
assert_eq 32 \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php.d/opcache.ini" opcache.interned_strings_buffer)" \
    '4 GiB OPcache interned strings profile'
assert_eq 40000 \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php.d/opcache.ini" opcache.max_accelerated_files)" \
    '4 GiB OPcache file profile'
assert_eq disable \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php.d/opcache.ini" opcache.jit)" \
    'OPcache JIT explicit disablement'
assert_eq 0 \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php.d/opcache.ini" opcache.jit_buffer_size)" \
    'OPcache JIT memory release'

PHP_FPM_DISABLE_FUNCTIONS='exec,stream_socket_server'
_deploy_phpfpm_conf
assert_eq 'exec,stream_socket_server' \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php-fpm.conf" 'php_admin_value[disable_functions]')" \
    'operator FPM denylist override'
set +e
(_validate_php_fpm_disable_functions 'exec, shell_exec') >/dev/null 2>&1
rc=$?
set -e
assert_eq 1 "$rc" 'FPM denylist whitespace rejection'
set +e
(_validate_php_fpm_disable_functions 'exec,EXEC') >/dev/null 2>&1
rc=$?
set -e
assert_eq 1 "$rc" 'FPM denylist duplicate rejection'
PHP_FPM_DISABLE_FUNCTIONS=''
_deploy_phpfpm_conf
assert_eq '' \
    "$(config_value "${PHP_CONFIG_DEST_DIR}/php-fpm.conf" 'php_admin_value[disable_functions]')" \
    'empty compatibility override'
PHP_FPM_DISABLE_FUNCTIONS='exec,passthru,shell_exec,system,popen,proc_open,pcntl_exec,pcntl_fork'
unset PHP_CONFIG_DEST_DIR PHP_CONFIG_PHP_BIN RAM_MB

PHP_EXTENSION_DIR_PROBE="${TEST_TMP}/php-extension-dir-probe"
cat > "$PHP_EXTENSION_DIR_PROBE" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " = *' -n '* ]]; then
    printf '/usr/local/php/lib/php/extensions/no-debug-non-zts-20240924'
else
    printf '/opt/legacy-php/lib/php/extensions/no-debug-non-zts-20230831'
fi
EOF
chmod 0700 "$PHP_EXTENSION_DIR_PROBE"
assert_eq '/opt/legacy-php/lib/php/extensions/no-debug-non-zts-20230831' \
    "$(_upgrade_php_extension_dir "$PHP_EXTENSION_DIR_PROBE" effective)" \
    'effective extension directory probe'
assert_eq '/usr/local/php/lib/php/extensions/no-debug-non-zts-20240924' \
    "$(_upgrade_php_extension_dir "$PHP_EXTENSION_DIR_PROBE" compiled)" \
    'compiled extension directory probe'
if _upgrade_php_extension_dir "$PHP_EXTENSION_DIR_PROBE" invalid >/dev/null 2>&1; then
    fail 'invalid PHP extension directory probe source must fail'
fi


PHP_UPGRADE_CONFIG_ROOT="${TEST_TMP}/php-config"
mkdir -p "${PHP_UPGRADE_CONFIG_ROOT}/php.d"
cat > "${PHP_UPGRADE_CONFIG_ROOT}/php.ini" <<'EOF'
extension_dir = "/opt/legacy-php/lib/php/extensions/no-debug-non-zts-20230831" ; effective ABI
memory_limit=768M
EOF
cat > "${PHP_UPGRADE_CONFIG_ROOT}/php.d/opcache.ini" <<'EOF'
zend_extension=opcache.so
opcache.memory_consumption=256
EOF
cat > "${PHP_UPGRADE_CONFIG_ROOT}/php.d/redis.ini" <<'EOF'
extension=redis.so
redis.session.locking_enabled=1
EOF
assert_eq redis "$(_upgrade_php_dynamic_extensions)" 'managed PHP extension inventory'
_upgrade_validate_php_extensions
PHP_UPGRADE_BIN=/usr/bin/true
PHP_CONFIG_SUMMARY=$(_upgrade_php_config_summary)
[[ "$PHP_CONFIG_SUMMARY" = *'PHP dynamic extensions: redis'* ]] \
    || fail 'PHP configuration summary must include managed extensions under nounset'
printf 'zend_extension=xdebug.so\n' > "${PHP_UPGRADE_CONFIG_ROOT}/php.d/xdebug.ini"
set +e
(_upgrade_validate_php_extensions) >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'unmanaged PHP extension refusal'
(
    _upgrade_runtime_version() {
        [[ "$1" = php ]] && printf '8.3.37'
    }
    _upgrade_select_php_target
    assert_eq "$PHP_83_VER" "$PHP_VER" 'inspection-compatible PHP patch target'
    _upgrade_validate_php_extensions
) || fail 'same-series inspection must preserve unmanaged dynamic extensions'

rm -f "${PHP_UPGRADE_CONFIG_ROOT}/php.d/xdebug.ini"

LEGACY_SCAN="${PHP_UPGRADE_CONFIG_ROOT}/legacy-conf.d"
mkdir -p "$LEGACY_SCAN"
printf 'extension=imagick.so\n' > "${LEGACY_SCAN}/008-imagick.ini"
PHP_UPGRADE_SCAN_DIR="$LEGACY_SCAN"
assert_eq imagick "$(_upgrade_php_dynamic_extensions)" \
    'runtime-discovered PHP scan directory inventory'
unset PHP_UPGRADE_SCAN_DIR

PHP_CONFIG_SNAPSHOT="${TEST_TMP}/php-config-snapshot"
PHP_CONFIG_LIVE="${TEST_TMP}/php-config-live"
cp -a "$PHP_UPGRADE_CONFIG_ROOT" "$PHP_CONFIG_SNAPSHOT"
cp -a "$PHP_UPGRADE_CONFIG_ROOT" "$PHP_CONFIG_LIVE"
printf 'old security baseline\n' > "${PHP_CONFIG_SNAPSHOT}/php.d/99-lnmp-security.ini"
printf 'worker_processes auto;\n' > "${TEST_TMP}/config.before"
cp "${TEST_TMP}/config.before" "${TEST_TMP}/config.after"
_upgrade_assert_config_unchanged "${TEST_TMP}/config.before" "${TEST_TMP}/config.after" \
    Test "${TEST_TMP}/config.diff"
assert_eq '# No configuration changes.' "$(cat "${TEST_TMP}/config.diff")" \
    'protected configuration diff evidence'
chmod 0600 "${TEST_TMP}/config.after"
if _upgrade_assert_config_unchanged "${TEST_TMP}/config.before" "${TEST_TMP}/config.after" \
        Test "${TEST_TMP}/config-metadata.diff" >/dev/null 2>&1; then
    fail 'changed configuration metadata must fail preservation'
fi
PHP_UPGRADE_OLD_EXT_DIR=/opt/legacy-php/lib/php/extensions/no-debug-non-zts-20230831
PHP_UPGRADE_NEW_EXT_DIR=/usr/local/php/lib/php/extensions/no-debug-non-zts-20240924
_upgrade_migrate_php_extension_dir "$PHP_CONFIG_LIVE" "${PHP_CONFIG_LIVE}/php.d" \
    "$PHP_UPGRADE_OLD_EXT_DIR" "$PHP_UPGRADE_NEW_EXT_DIR"
assert_eq \
    'extension_dir = "/usr/local/php/lib/php/extensions/no-debug-non-zts-20240924" ; effective ABI' \
    "$(grep '^extension_dir' "${PHP_CONFIG_LIVE}/php.ini")" \
    'PHP extension effective ABI directory migration across installation prefixes'
printf 'new security baseline\n' > "${PHP_CONFIG_LIVE}/php.d/99-lnmp-security.ini"
_upgrade_php_configs_preserved "$PHP_CONFIG_SNAPSHOT" "$PHP_CONFIG_LIVE" \
    || fail 'operator PHP configuration and extension tuning must be preserved'
printf 'extension=imap.so\n' > "${PHP_CONFIG_LIVE}/php.d/imap.ini"
_upgrade_php_configs_preserved "$PHP_CONFIG_SNAPSHOT" "$PHP_CONFIG_LIVE" \
    || fail 'managed extension activation migration must be allowed'
printf 'auto_prepend_file=/tmp/rogue.php\n' > "${PHP_CONFIG_LIVE}/php.d/rogue.ini"
if _upgrade_php_configs_preserved "$PHP_CONFIG_SNAPSHOT" "$PHP_CONFIG_LIVE" >/dev/null 2>&1; then
    fail 'unexpected active PHP configuration must fail preservation'
fi
rm -f "${PHP_CONFIG_LIVE}/php.d/rogue.ini"
printf 'memory_limit=256M\n' > "${PHP_CONFIG_LIVE}/php.ini"
if _upgrade_php_configs_preserved "$PHP_CONFIG_SNAPSHOT" "$PHP_CONFIG_LIVE" >/dev/null 2>&1; then
    fail 'changed php.ini must fail configuration preservation'
fi
unset PHP_UPGRADE_OLD_EXT_DIR PHP_UPGRADE_NEW_EXT_DIR

PHP_EXTENSION_STORE="${TEST_TMP}/php-extension-store"
PHP_EXTENSION_OLD="${TEST_TMP}/php-extension-old"
PHP_EXTENSION_ALIAS="${TEST_TMP}/php-extension-alias"
PHP_EXTENSION_COPY="${TEST_TMP}/php-extension-copy"
mkdir -p "$PHP_EXTENSION_STORE"
printf 'extension binary\n' > "${PHP_EXTENSION_STORE}/custom.so"
ln -s "$PHP_EXTENSION_STORE" "$PHP_EXTENSION_OLD"
ln -s "$PHP_EXTENSION_STORE" "$PHP_EXTENSION_ALIAS"
_upgrade_copy_php_extension_dir "$PHP_EXTENSION_OLD" "$PHP_EXTENSION_ALIAS" \
    || fail 'same-ABI extension preservation must accept aliases of the same directory'
_upgrade_copy_php_extension_dir "$PHP_EXTENSION_OLD" "$PHP_EXTENSION_COPY" \
    || fail 'same-ABI extension preservation must copy distinct directories'
cmp -s "${PHP_EXTENSION_STORE}/custom.so" "${PHP_EXTENSION_COPY}/custom.so" \
    || fail 'same-ABI extension preservation must retain custom extension binaries'

PHP_INI_SCAN_DIR="${TEST_TMP}/extension-ini"
mkdir -p "$PHP_INI_SCAN_DIR"
printf 'extension=redis.so\nredis.session.locking_enabled=1\n' > "${PHP_INI_SCAN_DIR}/custom.ini"
_enable_php_extension_ini redis
[[ ! -e "${PHP_INI_SCAN_DIR}/redis.ini" ]] \
    || fail 'existing noncanonical extension activation must not be duplicated'
assert_eq $'extension=redis.so\nredis.session.locking_enabled=1' \
    "$(cat "${PHP_INI_SCAN_DIR}/custom.ini")" 'extension tuning preservation'
_enable_php_extension_ini imagick
assert_eq 'extension=imagick.so' "$(cat "${PHP_INI_SCAN_DIR}/imagick.ini")" \
    'new extension activation'

printf 'Core\nRedis\nZend OPcache\n' > "${TEST_TMP}/modules.before"
printf 'Core\nRedis\nZend OPcache\njson\n' > "${TEST_TMP}/modules.after"
_upgrade_php_modules_preserved "${TEST_TMP}/modules.before" "${TEST_TMP}/modules.after" \
    || fail 'PHP module superset must pass'
printf 'Core\nZend OPcache\n' > "${TEST_TMP}/modules.after"
if _upgrade_php_modules_preserved "${TEST_TMP}/modules.before" "${TEST_TMP}/modules.after" >/dev/null 2>&1; then
    fail 'missing PHP module must fail capability preservation'
fi
unset PHP_UPGRADE_CONFIG_ROOT PHP_UPGRADE_BIN PHP_CONFIG_SUMMARY PHP_CONFIG_SNAPSHOT PHP_CONFIG_LIVE

assert_eq MISSING "$(_upgrade_version_status '' 1.0.0)" 'missing version'
assert_eq CURRENT "$(_upgrade_version_status 1.0.0 1.0.0)" 'current version'
assert_eq OUTDATED "$(_upgrade_version_status 1.0.0 1.0.1)" 'patch upgrade'
assert_eq AHEAD "$(_upgrade_version_status 1.1.0 1.0.9)" 'downgrade refusal'
assert_eq 2.12.0 "$WP_CLI_VER" 'WP-CLI stable compatible target'
assert_eq CURRENT "$(_upgrade_version_status 2.12.0 "$WP_CLI_VER")" \
    'WP-CLI 2.12 remains current'
assert_eq AHEAD "$(_upgrade_version_status 3.0.1 "$WP_CLI_VER")" \
    'WP-CLI 3.0.1 is preserved instead of downgraded'
assert_eq 8.4 "$(_upgrade_version_series 8.4.29)" 'PHP release series'
assert_eq 11.4 "$(_upgrade_version_series 11.4.13-MariaDB)" 'MariaDB release series'

_upgrade_requires_explicit_review php 8.3.15 8.4.29 \
    || fail 'PHP series transition must require review'
_upgrade_requires_explicit_review db 10.11.11 11.4.13 \
    || fail 'MariaDB series transition must require review'
_upgrade_requires_explicit_review nginx 1.26.3 1.30.7 \
    || fail 'Nginx series transition must require review'
_upgrade_requires_explicit_review redis 7.2.7 8.10.3 \
    || fail 'Redis major transition must require review'
_upgrade_requires_explicit_review wp-cli 2.12.0 3.0.1 \
    || fail 'WP-CLI major transition must require review'
! _upgrade_requires_explicit_review php 8.4.28 8.4.29 \
    || fail 'PHP patch upgrade must remain automatable'
! _upgrade_requires_explicit_review redis 8.10.1 8.10.3 \
    || fail 'Redis patch upgrade must remain automatable'
! _upgrade_requires_explicit_review wp-cli 3.0.0 3.0.1 \
    || fail 'WP-CLI patch upgrade must remain automatable'

(
    _upgrade_php_config_root() { printf '/usr/local/php/etc'; }
    _upgrade_php_scan_dir() { printf '/usr/local/php/etc/php.d'; }
    _upgrade_php_layout_supported
) || fail 'project-managed PHP layout must be upgradeable'
(
    _upgrade_php_config_root() { printf '/usr/local/php-8.2.35/etc'; }
    _upgrade_php_scan_dir() { printf '/usr/local/php-8.2.35/conf.d'; }
    _upgrade_php_layout_supported
) || fail 'versioned legacy PHP layout must be upgradeable'
if (
    _upgrade_php_config_root() { printf '/opt/php/etc'; }
    _upgrade_php_scan_dir() { printf '/opt/php/etc/conf.d'; }
    _upgrade_php_layout_supported
) >/dev/null 2>&1; then
    fail 'nonstandard PHP config roots must require an explicit migration'
fi


PROC_ROOT="${TEST_TMP}/proc"
EXPECTED_SERVICE_BIN="${TEST_TMP}/expected-nginx"
mkdir -p "${PROC_ROOT}/1234"
touch "$EXPECTED_SERVICE_BIN"
EXPECTED_SERVICE_BIN="$(readlink -f "$EXPECTED_SERVICE_BIN")"
ln -s "$EXPECTED_SERVICE_BIN" "${PROC_ROOT}/1234/exe"
LNMP_UPGRADE_PROC_ROOT="$PROC_ROOT"
LNMP_NGINX_PID_FILE="${TEST_TMP}/nginx.pid"
printf '1234\n' > "$LNMP_NGINX_PID_FILE"
systemctl() {
    fail 'Nginx process ownership must not depend on systemd'
}
_upgrade_service_owned nginx "$EXPECTED_SERVICE_BIN" \
    || fail 'live Nginx master using the expected binary must pass preflight'
EXPECTED_SERVICE_LINK="${TEST_TMP}/expected-nginx-link"
ln -s "$EXPECTED_SERVICE_BIN" "$EXPECTED_SERVICE_LINK"
_upgrade_service_owned nginx "$EXPECTED_SERVICE_LINK" \
    || fail 'symlinked expected service binary must resolve to the owned executable'
readlink() {
    if [[ "${1:-}" = -f && "${2:-}" = "${PROC_ROOT}/1234/exe" ]]; then
        printf '%s (deleted)\n' "$EXPECTED_SERVICE_BIN"
    else
        command readlink "$@"
    fi
}
if _upgrade_service_owned nginx "$EXPECTED_SERVICE_BIN" >/dev/null 2>&1; then
    fail 'deleted running service executable must fail preflight'
fi
unset -f readlink
rm -f "${PROC_ROOT}/1234/exe"
ln -s "${TEST_TMP}/unexpected-nginx" "${PROC_ROOT}/1234/exe"
if _upgrade_service_owned nginx "$EXPECTED_SERVICE_BIN" >/dev/null 2>&1; then
    fail 'unexpected systemd service binary must fail preflight'
fi
unset -f systemctl
unset LNMP_UPGRADE_PROC_ROOT LNMP_NGINX_PID_FILE
SYSTEMD_PROC_ROOT="${TEST_TMP}/systemd-proc"
SYSTEMD_CGROUP_ROOT="${TEST_TMP}/systemd-cgroup"
SYSTEMD_EXPECTED="${TEST_TMP}/expected-mysqld"
SYSTEMD_WRAPPER="${TEST_TMP}/mysqld-safe-wrapper"
mkdir -p \
    "${SYSTEMD_PROC_ROOT}/2100" \
    "${SYSTEMD_PROC_ROOT}/2200" \
    "${SYSTEMD_CGROUP_ROOT}/system.slice/mysql.service"
touch "$SYSTEMD_EXPECTED" "$SYSTEMD_WRAPPER"
SYSTEMD_EXPECTED=$(readlink -f "$SYSTEMD_EXPECTED")
ln -s "$SYSTEMD_WRAPPER" "${SYSTEMD_PROC_ROOT}/2100/exe"
ln -s "$SYSTEMD_EXPECTED" "${SYSTEMD_PROC_ROOT}/2200/exe"
printf '2100\n2200\n' \
    > "${SYSTEMD_CGROUP_ROOT}/system.slice/mysql.service/cgroup.procs"
LNMP_UPGRADE_PROC_ROOT="$SYSTEMD_PROC_ROOT"
LNMP_UPGRADE_CGROUP_ROOT="$SYSTEMD_CGROUP_ROOT"
SYSTEMD_SERVICE_TYPE=forking
systemctl() {
    case "$*" in
        'is-active mysql') printf 'active\n' ;;
        'show mysql -p MainPID --value') printf '2100\n' ;;
        'show mysql -p Type --value') printf '%s\n' "$SYSTEMD_SERVICE_TYPE" ;;
        'show mysql -p ControlGroup --value') printf '/system.slice/mysql.service\n' ;;
        *) return 1 ;;
    esac
}
_upgrade_service_owned mysql "$SYSTEMD_EXPECTED" \
    || fail 'forking service must accept one expected daemon in its systemd cgroup'
rm -f "${SYSTEMD_CGROUP_ROOT}/system.slice/mysql.service/cgroup.procs"
mkdir -p "${SYSTEMD_CGROUP_ROOT}/systemd/system.slice/mysql.service"
printf '2100\n2200\n' \
    > "${SYSTEMD_CGROUP_ROOT}/systemd/system.slice/mysql.service/cgroup.procs"
_upgrade_service_owned mysql "$SYSTEMD_EXPECTED" \
    || fail 'cgroup-v1 systemd hierarchy must verify a forking service daemon'
SYSTEMD_SERVICE_TYPE=simple
if _upgrade_service_owned mysql "$SYSTEMD_EXPECTED" >/dev/null 2>&1; then
    fail 'non-forking service must not substitute a child for an unexpected MainPID'
fi
SYSTEMD_SERVICE_TYPE=forking
mkdir -p "${SYSTEMD_PROC_ROOT}/2300"
ln -s "$SYSTEMD_EXPECTED" "${SYSTEMD_PROC_ROOT}/2300/exe"
printf '2100\n2200\n2300\n' \
    > "${SYSTEMD_CGROUP_ROOT}/system.slice/mysql.service/cgroup.procs"
if _upgrade_service_owned mysql "$SYSTEMD_EXPECTED" >/dev/null 2>&1; then
    fail 'ambiguous expected daemons in one service cgroup must fail preflight'
fi
unset -f systemctl
unset LNMP_UPGRADE_PROC_ROOT LNMP_UPGRADE_CGROUP_ROOT SYSTEMD_SERVICE_TYPE


(
    proc_root="${TEST_TMP}/worker-proc"
    mkdir -p \
        "${proc_root}/202/task/202" \
        "${proc_root}/202/net" \
        "${proc_root}/301/fd"
    printf '301\n' > "${proc_root}/202/task/202/children"
    cat > "${proc_root}/202/net/udp" <<'EOF'
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100007F:01BB 00000000:0000 07 00000000:00000000 00:00000000 00000000 0 0 777
EOF
    ln -s 'socket:[777]' "${proc_root}/301/fd/7"
    assert_eq '301 ' "$(_nginx_worker_children 202 "$proc_root")" \
        'Nginx worker discovery through a UDP listener'
    rm -f "${proc_root}/202/net/udp" "${proc_root}/301/fd/7"
    cat > "${proc_root}/202/net/unix" <<'EOF'
Num       RefCount Protocol Flags    Type St Inode Path
00000000: 00000002 00000000 00010000 0001 01 888 /tmp/nginx.sock
EOF
    ln -s 'socket:[888]' "${proc_root}/301/fd/8"
    assert_eq '301 ' "$(_nginx_worker_children 202 "$proc_root")" \
        'Nginx worker discovery through a Unix listener'
) || exit 1

(
    counter="${TEST_TMP}/transient-worker-counter"
    printf '0\n' > "$counter"
    sleep() { :; }
    _nginx_worker_children() {
        local value
        value=$(<"$counter")
        value=$((value + 1))
        printf '%s\n' "$value" > "$counter"
        if (( value == 1 )); then
            printf '301 '
        else
            printf '302 '
        fi
    }
    if _upgrade_nginx_has_stable_worker 202; then
        fail 'Nginx replacement health must reject a transient socket-bearing worker'
    fi
) || exit 1

(
    calls=0
    sleep() { :; }
    _nginx_worker_children() {
        calls=$((calls + 1))
        printf '301 '
    }
    _upgrade_nginx_has_stable_worker 202 \
        || fail 'Nginx replacement health must accept a stable socket-bearing worker'
) || exit 1

(
    declare -a SIGNALS=()
    kill() {
        SIGNALS+=("$*")
        return 0
    }
    _upgrade_wait_for_process_exit() {
        [[ "$1" = 101 ]]
    }
    _upgrade_nginx_has_stable_worker() {
        [[ "$1" = 202 ]]
    }
    _upgrade_nginx_retire_old_master 101 202 \
        || fail 'Nginx old master must retire after a normal graceful drain'
    assert_eq '-QUIT 101|-0 202' "$(IFS='|'; printf '%s' "${SIGNALS[*]}")" \
        'Nginx normal drain signals'
) || exit 1

(
    declare -a SIGNALS=()
    WAIT_CALLS=0
    kill() {
        SIGNALS+=("$*")
        return 0
    }
    _upgrade_wait_for_process_exit() {
        WAIT_CALLS=$((WAIT_CALLS + 1))
        ((WAIT_CALLS >= 2))
    }
    _upgrade_nginx_has_stable_worker() {
        [[ "$1" = 202 ]]
    }
    _upgrade_nginx_retire_old_master 101 202 \
        || fail 'Nginx old master must be terminated after its graceful drain timeout'
    assert_eq '-QUIT 101|-0 202|-TERM 101|-0 202' \
        "$(IFS='|'; printf '%s' "${SIGNALS[*]}")" \
        'Nginx timed-out drain signals'
) || exit 1

(
    declare -a SIGNALS=()
    kill() {
        SIGNALS+=("$*")
        return 0
    }
    _upgrade_wait_for_process_exit() {
        return 1
    }
    _upgrade_nginx_has_stable_worker() {
        return 1
    }
    if _upgrade_nginx_retire_old_master 101 202 >/dev/null 2>&1; then
        fail 'Nginx must not terminate the old generation when the new generation has no live worker'
    fi
    assert_eq '-QUIT 101|-0 202' "$(IFS='|'; printf '%s' "${SIGNALS[*]}")" \
        'Nginx unhealthy replacement signals'
) || exit 1

ATOMIC_SOURCE="${TEST_TMP}/atomic-source"
ATOMIC_DEST="${TEST_TMP}/atomic-destination"
printf 'old\n' > "$ATOMIC_DEST"
printf 'new\n' > "$ATOMIC_SOURCE"
_upgrade_install_file_atomically "$ATOMIC_SOURCE" "$ATOMIC_DEST" \
    || fail 'atomic file activation must succeed'
assert_eq new "$(cat "$ATOMIC_DEST")" 'atomic file activation content'
[[ ! -e "${ATOMIC_DEST}.lnmp-new" ]] \
    || fail 'atomic file activation must consume its staged path'
SSL_SAFE_DIR="${TEST_TMP}/nginx-ssl-safe"
mkdir -p "$SSL_SAFE_DIR"
cat > "${SSL_SAFE_DIR}/site.conf" <<'EOF'
server
{
    listen 80;
    listen 443 ssl http2;
    location / {
        try_files $uri =404;
    }
    ssl on;
}
server {
    listen 80;
    ssl off;
}
EOF
chmod 0640 "${SSL_SAFE_DIR}/site.conf"
_upgrade_nginx_migrate_redundant_ssl_on "$SSL_SAFE_DIR" \
    || fail 'redundant legacy Nginx SSL directive must migrate'
if grep -Eq '^[[:space:]]*ssl[[:space:]]+(on|off)' "${SSL_SAFE_DIR}/site.conf"; then
    fail 'legacy Nginx SSL directive must be removed'
fi
assert_eq 640 "$(_upgrade_file_metadata "${SSL_SAFE_DIR}/site.conf" | cut -d: -f1)" \
    'Nginx SSL migration file mode'

SSL_UNSAFE_DIR="${TEST_TMP}/nginx-ssl-unsafe"
mkdir -p "$SSL_UNSAFE_DIR"
cat > "${SSL_UNSAFE_DIR}/site.conf" <<'EOF'
server {
    listen 443;
    ssl on;
}
EOF
cp "${SSL_UNSAFE_DIR}/site.conf" "${SSL_UNSAFE_DIR}/site.before"
if _upgrade_nginx_migrate_redundant_ssl_on "$SSL_UNSAFE_DIR" >/dev/null 2>&1; then
    fail 'non-redundant legacy Nginx SSL directive must block migration'
fi
cmp -s "${SSL_UNSAFE_DIR}/site.before" "${SSL_UNSAFE_DIR}/site.conf" \
    || fail 'blocked Nginx SSL migration must not change configuration'
SSL_ACTIVE_DIR="${TEST_TMP}/nginx-ssl-active"
mkdir -p "${SSL_ACTIVE_DIR}/bak"
cp "${SSL_SAFE_DIR}/site.conf" "${SSL_ACTIVE_DIR}/site.conf"
cat >> "${SSL_ACTIVE_DIR}/site.conf" <<'EOF'
server {
    listen 443 ssl;
    ssl on;
}
EOF
cp "${SSL_UNSAFE_DIR}/site.before" "${SSL_ACTIVE_DIR}/bak/inactive.conf"
printf '%s\n' "${SSL_ACTIVE_DIR}/site.conf" > "${SSL_ACTIVE_DIR}/active.manifest"
_upgrade_nginx_migrate_redundant_ssl_on "$SSL_ACTIVE_DIR" \
    "${SSL_ACTIVE_DIR}/active.manifest" \
    || fail 'active Nginx configuration migration must ignore inactive backups'
if grep -Eq '^[[:space:]]*ssl[[:space:]]+on' "${SSL_ACTIVE_DIR}/site.conf"; then
    fail 'active Nginx legacy SSL directive must be removed'
fi
grep -Eq '^[[:space:]]*ssl[[:space:]]+on' "${SSL_ACTIVE_DIR}/bak/inactive.conf" \
    || fail 'inactive Nginx backup must remain unchanged'



OS_VER=18.04
OS_CODENAME=bionic
INSTALL_TARGET=nginx
LNMP_UPGRADE_MODE=1
LNMP_UPGRADE_OS_SAFE_COMPONENTS=1
LNMP_ALLOW_UNSUPPORTED_OS_UPGRADE=1
check_os_support >/dev/null
if (LNMP_UPGRADE_MODE=0; check_os_support) >/dev/null 2>&1; then
    fail 'unsupported OS override must not permit a fresh installation'
fi
# shellcheck disable=SC2030  # The rejected value is intentionally isolated from the parent test shell.
if (LNMP_UPGRADE_OS_SAFE_COMPONENTS=0; check_os_support) >/dev/null 2>&1; then
    fail 'unsupported OS override must not permit non-Nginx/PHP upgrade components'
fi
unset LNMP_ALLOW_UNSUPPORTED_OS_UPGRADE LNMP_UPGRADE_MODE LNMP_UPGRADE_OS_SAFE_COMPONENTS INSTALL_TARGET


LNMP_UPGRADE_FREE_KB=5242880
_upgrade_validate_capacity
set +e
(LNMP_UPGRADE_FREE_KB=1048576; _upgrade_validate_capacity) >/dev/null 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'insufficient upgrade capacity exit code'
unset LNMP_UPGRADE_FREE_KB

assert_eq 0 \
    "$(LNMP_UPGRADE_BUILD_MEMORY_MB=4096 _upgrade_required_build_swap_mb)" \
    'sufficient PHP build memory needs no temporary swap'
assert_eq 2596 \
    "$(LNMP_UPGRADE_BUILD_MEMORY_MB=1500 _upgrade_required_build_swap_mb)" \
    'low-memory PHP build temporary swap size'

BUILD_MEMINFO="${TEST_TMP}/build-memory.meminfo"
cat > "$BUILD_MEMINFO" <<'EOF'
MemTotal:        4194304 kB
MemAvailable:    2097152 kB
SwapTotal:        524288 kB
SwapFree:         262144 kB
EOF
assert_eq 2304 \
    "$(LNMP_UPGRADE_MEMINFO_FILE="$BUILD_MEMINFO" _upgrade_build_memory_mb)" \
    'PHP build memory uses currently available RAM plus free swap'
assert_eq 1792 \
    "$(LNMP_UPGRADE_MEMINFO_FILE="$BUILD_MEMINFO" _upgrade_required_build_swap_mb)" \
    'PHP build swap covers consumed RAM and swap capacity'

BUILD_SWAP_BIN="${TEST_TMP}/build-swap-bin"
BUILD_SWAP_FILE="${TEST_TMP}/state/upgrade-build.swap"
BUILD_SWAP_ACTIVE="${TEST_TMP}/active-swaps"
BUILD_SWAP_CALLS="${TEST_TMP}/build-swap-calls"
mkdir -p "$BUILD_SWAP_BIN"
: > "$BUILD_SWAP_ACTIVE"
: > "$BUILD_SWAP_CALLS"
cat > "${BUILD_SWAP_BIN}/fallocate" <<'EOF'
#!/usr/bin/env bash
printf 'fallocate %s\n' "$*" >> "$BUILD_SWAP_CALLS"
: > "${@: -1}"
EOF
cat > "${BUILD_SWAP_BIN}/mkswap" <<'EOF'
#!/usr/bin/env bash
printf 'mkswap %s\n' "$*" >> "$BUILD_SWAP_CALLS"
EOF
cat > "${BUILD_SWAP_BIN}/swapon" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" > "$BUILD_SWAP_ACTIVE"
printf 'swapon %s\n' "$*" >> "$BUILD_SWAP_CALLS"
EOF
cat > "${BUILD_SWAP_BIN}/swapoff" <<'EOF'
#!/usr/bin/env bash
grep -qx "$1" "$BUILD_SWAP_ACTIVE" || exit 96
: > "$BUILD_SWAP_ACTIVE"
printf 'swapoff %s\n' "$*" >> "$BUILD_SWAP_CALLS"
EOF
chmod +x "${BUILD_SWAP_BIN}/"{fallocate,mkswap,swapon,swapoff}
export BUILD_SWAP_ACTIVE BUILD_SWAP_CALLS
PATH="${BUILD_SWAP_BIN}:${PATH}" \
LNMP_UPGRADE_BUILD_MEMORY_MB=3500 \
LNMP_UPGRADE_BUILD_SWAP_FILE="$BUILD_SWAP_FILE" \
LNMP_UPGRADE_ACTIVE_SWAPS_FILE="$BUILD_SWAP_ACTIVE" \
LNMP_UPGRADE_FREE_KB=5242880 \
    _upgrade_prepare_build_swap php
[[ -f "$BUILD_SWAP_FILE" ]] || fail 'low-memory PHP build must create temporary swap'
assert_eq 600 "$(_upgrade_file_metadata "$BUILD_SWAP_FILE" | cut -d: -f1)" \
    'temporary PHP build swap mode'
grep -q '^swapon ' "$BUILD_SWAP_CALLS" \
    || fail 'low-memory PHP build must activate temporary swap'
PATH="${BUILD_SWAP_BIN}:${PATH}" \
LNMP_UPGRADE_ACTIVE_SWAPS_FILE="$BUILD_SWAP_ACTIVE" \
    _upgrade_cleanup_build_swap n "$BUILD_SWAP_FILE"
[[ ! -e "$BUILD_SWAP_FILE" ]] || fail 'temporary PHP build swap must be removed'
grep -q '^swapoff ' "$BUILD_SWAP_CALLS" \
    || fail 'temporary PHP build swap must be deactivated before removal'
unset BUILD_SWAP_ACTIVE BUILD_SWAP_CALLS _UPGRADE_BUILD_SWAP_FILE

LNMP_SOURCE_CACHE_ROOT="${TEST_TMP}/source-cache"
mkdir -p "$LNMP_SOURCE_CACHE_ROOT"
printf 'temporary\n' > "${LNMP_SOURCE_CACHE_ROOT}/artifact"
_upgrade_cleanup_source_cache y >/dev/null
[[ -f "${LNMP_SOURCE_CACHE_ROOT}/artifact" ]] \
    || fail 'source-cache dry-run must not remove artifacts'
_upgrade_cleanup_source_cache n >/dev/null
[[ ! -e "$LNMP_SOURCE_CACHE_ROOT" ]] \
    || fail 'source-cache cleanup must remove transient artifacts'
mkdir -p "${LNMP_SOURCE_CACHE_ROOT}/custom-module"
Nginx_Modules_Options="--add-module=${LNMP_SOURCE_CACHE_ROOT}/custom-module"
_upgrade_cleanup_source_cache n >/dev/null
[[ -d "$LNMP_SOURCE_CACHE_ROOT" ]] \
    || fail 'source cache referenced by a configured Nginx module must be preserved'
rm -rf "$LNMP_SOURCE_CACHE_ROOT"
Nginx_Modules_Options=''
unset LNMP_SOURCE_CACHE_ROOT

LNMP_UPGRADE_BACKUP_DIR="${TEST_TMP}/backups"
LNMP_UPGRADE_BACKUP_DAYS=0
LNMP_UPGRADE_BACKUP_RETAIN=3
mkdir -p "$LNMP_UPGRADE_BACKUP_DIR"
BACKUP_ROOT=$(_upgrade_backup_root nginx)
assert_eq pending "$(cat "${BACKUP_ROOT}/status")" 'new rollback backup lifecycle'
assert_eq 700 "$(_upgrade_file_metadata "$BACKUP_ROOT" | cut -d: -f1)" \
    'rollback backup directory mode'
assert_eq 600 "$(_upgrade_file_metadata "${BACKUP_ROOT}/status" | cut -d: -f1)" \
    'rollback backup status mode'
_upgrade_mark_backup "$BACKUP_ROOT" completed
FAKE_DB_DUMP="${TEST_TMP}/fake-db-dump"
cat > "$FAKE_DB_DUMP" <<'EOF'
#!/usr/bin/env bash
[[ "$*" = '--defaults-extra-file=/root/.my.cnf --all-databases --single-transaction --routines --events --triggers' ]] \
    || exit 91
printf '%s\n' 'CREATE DATABASE protected_backup;'
EOF
chmod +x "$FAKE_DB_DUMP"
LOGICAL_DUMP="${BACKUP_ROOT}/all-databases.sql.gz"
_upgrade_create_logical_backup "$FAKE_DB_DUMP" "$LOGICAL_DUMP"
assert_eq 600 "$(_upgrade_file_metadata "$LOGICAL_DUMP" | cut -d: -f1)" \
    'database logical backup mode'
assert_eq 'CREATE DATABASE protected_backup;' "$(gzip -dc "$LOGICAL_DUMP")" \
    'database logical backup content'
FAILING_DB_DUMP="${TEST_TMP}/failing-db-dump"
cat > "$FAILING_DB_DUMP" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'incomplete dump'
exit 92
EOF
chmod +x "$FAILING_DB_DUMP"
FAILED_LOGICAL_DUMP="${BACKUP_ROOT}/failed-all-databases.sql.gz"
set +e
(_upgrade_create_logical_backup "$FAILING_DB_DUMP" "$FAILED_LOGICAL_DUMP") \
    >/dev/null 2>&1
failed_dump_rc=$?
set -e
[[ "$failed_dump_rc" -ne 0 ]] || fail 'failing database dump pipeline must fail the upgrade'
[[ ! -e "$FAILED_LOGICAL_DUMP" ]] || fail 'incomplete database logical backup must be removed'
for i in 1 2 3 4 5; do
    mkdir "${LNMP_UPGRADE_BACKUP_DIR}/2020010100000${i}-nginx-test"
    printf 'completed\n' > "${LNMP_UPGRADE_BACKUP_DIR}/2020010100000${i}-nginx-test/status"
    touch -t 202001010000 "${LNMP_UPGRADE_BACKUP_DIR}/2020010100000${i}-nginx-test"
done
mkdir "${LNMP_UPGRADE_BACKUP_DIR}/20200101000006-nginx-pending"
printf 'pending\n' > "${LNMP_UPGRADE_BACKUP_DIR}/20200101000006-nginx-pending/status"
touch -t 202001010000 "${LNMP_UPGRADE_BACKUP_DIR}/20200101000006-nginx-pending"
_upgrade_prune_backups y >/dev/null
assert_eq 6 "$(find "$LNMP_UPGRADE_BACKUP_DIR" -name status -exec grep -l '^completed$' {} \; | wc -l | tr -d ' ')" \
    'backup cleanup dry-run'
_upgrade_prune_backups n >/dev/null
assert_eq 3 "$(find "$LNMP_UPGRADE_BACKUP_DIR" -name status -exec grep -l '^completed$' {} \; | wc -l | tr -d ' ')" \
    'minimum completed rollback retention'
[[ -f "${LNMP_UPGRADE_BACKUP_DIR}/20200101000006-nginx-pending/status" ]] \
    || fail 'pending rollback backup must never be pruned'
unset LNMP_UPGRADE_BACKUP_DIR LNMP_UPGRADE_BACKUP_DAYS LNMP_UPGRADE_BACKUP_RETAIN

export REDIS_INSTALL_MAKE_CALLS="${TEST_TMP}/redis-install-make-calls"
(
    nproc() { printf '2\n'; }
    make() { printf '%s\n' "$*" >> "$REDIS_INSTALL_MAKE_CALLS"; }
    systemctl() { [[ "$*" = 'stop redis' ]]; }
    download_src() { :; }
    tar_cd() { :; }
    record_installed_version() { :; }
    log_info() { :; }
    log_ok() { :; }
    ln() { :; }
    install_redis_server upgrade
)
assert_eq $'-j2 build redis\n-C src PREFIX=/usr/local/redis install' \
    "$(cat "$REDIS_INSTALL_MAKE_CALLS")" \
    'Redis standalone core build and install targets'

cat > "${TEST_TMP}/redis-cli" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$REDIS_ARGS_FILE"
printf 'NOAUTH Authentication required.\n'
exit 1
EOF
chmod +x "${TEST_TMP}/redis-cli"
cat > "${TEST_TMP}/redis.conf" <<'EOF'
bind 127.0.0.1
port 6380
EOF
export REDIS_ARGS_FILE="${TEST_TMP}/redis-args"
REDIS_CLI_BIN="${TEST_TMP}/redis-cli"
REDIS_CONFIG_FILE="${TEST_TMP}/redis.conf"
systemctl() { return 1; }
_upgrade_redis_wait || fail 'NOAUTH must prove that Redis is command-ready'
assert_eq '-p 6380 ping' "$(cat "$REDIS_ARGS_FILE")" 'custom Redis port readiness'

cat > "${TEST_TMP}/redis-cli" <<'EOF'
#!/usr/bin/env bash
printf 'Could not connect to Redis\\n' >&2
exit 1
EOF
systemctl() { return 0; }
if _upgrade_redis_wait; then
    fail 'failed Redis service must not be reported ready'
fi
unset -f systemctl
declare -A SERVICE_STATE=(
    [mariadb]=active
    [php-fpm]=active
    [nginx]=active
)
SYSTEMCTL_CALLS=''
SYSTEMCTL_FAIL_START=''
systemctl() {
    local action="$1" service
    case "$action" in
        is-active)
            service="${3:-${2:-}}"
            [[ "${SERVICE_STATE[$service]:-inactive}" = active ]]
            ;;
        start)
            service="$2"
            SYSTEMCTL_CALLS+="${SYSTEMCTL_CALLS:+ }start:${service}"
            [[ "$service" != "$SYSTEMCTL_FAIL_START" ]] || return 1
            SERVICE_STATE[$service]=active
            ;;
        *) return 90 ;;
    esac
}
assert_eq $'php-fpm\nnginx' \
    "$(_upgrade_capture_active_services php-fpm nginx)" \
    'active database-dependent service inventory'
SERVICE_STATE[php-fpm]=inactive
SERVICE_STATE[nginx]=inactive
_upgrade_restore_active_services php-fpm nginx \
    || fail 'previously active web services must recover after a database restart'
assert_eq 'start:php-fpm start:nginx' "$SYSTEMCTL_CALLS" \
    'database-dependent service restart order'
SERVICE_STATE[php-fpm]=inactive
SERVICE_STATE[nginx]=inactive
SYSTEMCTL_CALLS=''
PHP_UPGRADE_ACTIVE_DEPENDENTS=(nginx)
_php_fpm_master_pid() { printf '123'; }
readlink() { printf '/usr/local/php/sbin/php-fpm'; }
_start_php_fpm_candidate /usr/local/php /usr/local/php/etc/php-fpm.conf php-fpm \
    || fail 'PHP activation must restore a previously active Nginx dependency'
assert_eq 'start:php-fpm start:nginx' "$SYSTEMCTL_CALLS" \
    'PHP activation dependent-service restart order'
unset -f _php_fpm_master_pid readlink
unset PHP_UPGRADE_ACTIVE_DEPENDENTS
SERVICE_STATE[nginx]=inactive
SYSTEMCTL_FAIL_START=nginx
if _upgrade_restore_active_services nginx; then
    fail 'database upgrade must fail when a previously active web service cannot restart'
fi
unset -f systemctl
unset SERVICE_STATE SYSTEMCTL_CALLS SYSTEMCTL_FAIL_START


NGINX_BUILD_OUTPUT='nginx version: nginx/1.30.4 configure arguments: --with-http_ssl_module --add-module=/opt/custom-nginx-module'
Nginx_Modules_Options=''
Enable_Nginx_Lua=n
set +e
(_upgrade_validate_nginx_modules) >/dev/null 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'untracked Nginx module refusal'
Nginx_Modules_Options='--add-module=/opt/custom-nginx-module'
_upgrade_validate_nginx_modules
NGINX_BUILD_OUTPUT='nginx version: nginx/1.30.4 configure arguments: --add-module=/tmp/lua-nginx-module-0.10.29 --add-module=/tmp/ngx_devel_kit-0.3.4'
Nginx_Modules_Options=''
Enable_Nginx_Lua=y
_upgrade_validate_nginx_modules
unset REDIS_CLI_BIN REDIS_CONFIG_FILE REDIS_ARGS_FILE
NGINX_BUILD_OUTPUT='nginx version: nginx/1.30.7 configure arguments: --with-http_ssl_module'

# Model versions installed by historical repository releases. These paths are
# intentionally classified without using the production host's filesystem.
declare -A RUNTIME=(
    [nginx]=1.26.3
    [php]=8.3.15
    [db]=10.11.11
    [redis]=7.2.7
)
_upgrade_runtime_version() { printf '%s' "${RUNTIME[$1]:-}"; }
_upgrade_state_or_empty() {
    case "$1" in
        OPENSSL) printf '%s' "$OPENSSL_TARGET_LABEL" ;;
        LUA_RESTY_CORE) printf '%s' "$LUA_RESTY_CORE_VER" ;;
        LUA_RESTY_LRUCACHE) printf '%s' "$LUA_RESTY_LRUCACHE_VER" ;;
    esac
}
_upgrade_php_security_hardened() { return 0; }
_upgrade_generated_phpinfo_absent() { return 0; }
assert_eq 8.3.38 "$(_upgrade_target_version php)" 'PHP 8.3 patch target'
RUNTIME[php]=8.2.35
assert_eq 8.2.37 "$(_upgrade_target_version php)" 'PHP 8.2 patch target'
RUNTIME[php]=8.5.12
assert_eq 8.5.14 "$(_upgrade_target_version php)" 'PHP 8.5 patch target'
RUNTIME[php]=8.3.15
Enable_Nginx_Openssl=n
assert_eq REVIEW "$(_upgrade_component_status nginx)" 'v1.3 Nginx transition'
assert_eq OUTDATED "$(_upgrade_component_status php)" 'historical PHP release-series patch transition'
assert_eq REVIEW "$(_upgrade_component_status db)" 'v1.3 MariaDB transition'
assert_eq REVIEW "$(_upgrade_component_status redis)" 'v1.3 Redis transition'

RUNTIME[nginx]=1.30.4
RUNTIME[php]=8.4.25
RUNTIME[db]=11.4.14
RUNTIME[redis]=8.10.1
assert_eq OUTDATED "$(_upgrade_component_status nginx)" 'v1.6 Nginx patch transition'
assert_eq OUTDATED "$(_upgrade_component_status php)" 'v1.6 PHP patch transition'
assert_eq CURRENT "$(_upgrade_component_status db)" 'v1.6 MariaDB target'
assert_eq OUTDATED "$(_upgrade_component_status redis)" 'v1.6 Redis patch transition'

LNMP_NGINX_LUA_SHARE_DIR="${TEST_TMP}/nginx-lua-share"
mkdir -p "${LNMP_NGINX_LUA_SHARE_DIR}/resty"
: > "${LNMP_NGINX_LUA_SHARE_DIR}/resty/core.lua"
: > "${LNMP_NGINX_LUA_SHARE_DIR}/resty/lrucache.lua"
RUNTIME[nginx]="$NGINX_VER"
assert_eq CURRENT "$(_upgrade_component_status nginx)" \
    'current Lua-enabled Nginx runtime'
rm -f "${LNMP_NGINX_LUA_SHARE_DIR}/resty/core.lua"
assert_eq OUTDATED "$(_upgrade_component_status nginx)" \
    'missing Lua runtime forces Nginx reconciliation'
: > "${LNMP_NGINX_LUA_SHARE_DIR}/resty/core.lua"

LNMP_NGINX_RUNTIME_PREFIX="${TEST_TMP}/nginx-runtime-prefix"
LUA_RUNTIME_BACKUP="${TEST_TMP}/nginx-runtime-backup"
mkdir -p \
    "${LNMP_NGINX_RUNTIME_PREFIX}/bin" \
    "${LNMP_NGINX_RUNTIME_PREFIX}/include/luajit-2.1" \
    "${LNMP_NGINX_RUNTIME_PREFIX}/lib/pkgconfig" \
    "${LNMP_NGINX_RUNTIME_PREFIX}/share/luajit-2.1/jit" \
    "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/operator" \
    "${LNMP_NGINX_RUNTIME_PREFIX}/share/man/man1"
printf '%s\n' old-luajit > "${LNMP_NGINX_RUNTIME_PREFIX}/bin/luajit-2.1"
ln -s luajit-2.1 "${LNMP_NGINX_RUNTIME_PREFIX}/bin/luajit"
printf '%s\n' old-header > "${LNMP_NGINX_RUNTIME_PREFIX}/include/luajit-2.1/lua.h"
printf '%s\n' old-library > "${LNMP_NGINX_RUNTIME_PREFIX}/lib/libluajit-5.1.so"
printf '%s\n' old-pkgconfig > "${LNMP_NGINX_RUNTIME_PREFIX}/lib/pkgconfig/luajit.pc"
printf '%s\n' old-jit > "${LNMP_NGINX_RUNTIME_PREFIX}/share/luajit-2.1/jit/init.lua"
printf '%s\n' old-core > "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/resty-core.lua"
printf '%s\n' operator > "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/operator/custom.lua"
printf '%s\n' old-manual > "${LNMP_NGINX_RUNTIME_PREFIX}/share/man/man1/luajit.1"
printf '%s\n' unrelated > "${LNMP_NGINX_RUNTIME_PREFIX}/bin/operator-tool"
_upgrade_backup_nginx_runtime_libs "$LUA_RUNTIME_BACKUP"
printf '%s\n' new-luajit > "${LNMP_NGINX_RUNTIME_PREFIX}/bin/luajit-2.1"
printf '%s\n' new-header > "${LNMP_NGINX_RUNTIME_PREFIX}/include/luajit-2.1/lua.h"
printf '%s\n' new-core > "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/resty-core.lua"
rm -f "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/operator/custom.lua"
printf '%s\n' candidate > "${LNMP_NGINX_RUNTIME_PREFIX}/bin/luajit-candidate"
mkdir -p "${LNMP_NGINX_RUNTIME_PREFIX}/share/luajit-candidate"
LDCONFIG_CALLS=0
ldconfig() {
    LDCONFIG_CALLS=$((LDCONFIG_CALLS + 1))
}
_upgrade_restore_nginx_runtime_libs "$LUA_RUNTIME_BACKUP"
assert_eq old-luajit "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/bin/luajit-2.1")" \
    'Nginx LuaJIT executable rollback'
assert_eq old-header "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/include/luajit-2.1/lua.h")" \
    'Nginx LuaJIT headers rollback'
assert_eq old-library "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/lib/libluajit-5.1.so")" \
    'Nginx LuaJIT library rollback'
assert_eq old-pkgconfig "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/lib/pkgconfig/luajit.pc")" \
    'Nginx LuaJIT pkg-config rollback'
assert_eq old-jit "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/share/luajit-2.1/jit/init.lua")" \
    'Nginx LuaJIT modules rollback'
assert_eq old-core "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/resty-core.lua")" \
    'Nginx Resty runtime rollback'
assert_eq operator "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/share/lua/5.1/operator/custom.lua")" \
    'operator Lua runtime rollback'
assert_eq old-manual "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/share/man/man1/luajit.1")" \
    'Nginx LuaJIT manual rollback'
assert_eq unrelated "$(cat "${LNMP_NGINX_RUNTIME_PREFIX}/bin/operator-tool")" \
    'unrelated local executable preservation'
[[ ! -e "${LNMP_NGINX_RUNTIME_PREFIX}/bin/luajit-candidate" ]] \
    || fail 'Nginx rollback retained a candidate LuaJIT executable'
[[ ! -e "${LNMP_NGINX_RUNTIME_PREFIX}/share/luajit-candidate" ]] \
    || fail 'Nginx rollback retained candidate LuaJIT modules'
assert_eq 1 "$LDCONFIG_CALLS" 'Nginx runtime rollback linker cache refresh'
unset -f ldconfig

CROWDSEC_RECONCILE_ROOT="${TEST_TMP}/crowdsec-reconcile"
LNMP_NGINX_CONF_DIR="${CROWDSEC_RECONCILE_ROOT}/nginx"
CROWDSEC_BOUNCER_CONFIG="${CROWDSEC_RECONCILE_ROOT}/bouncer.conf"
mkdir -p "${LNMP_NGINX_CONF_DIR}/security/enforcement.d" \
    "${CROWDSEC_RECONCILE_ROOT}/cjson"
: > "$CROWDSEC_BOUNCER_CONFIG"
: > "${CROWDSEC_RECONCILE_ROOT}/cjson/cjson.so"
printf '%s\n' '# legacy managed include' \
    > "${LNMP_NGINX_CONF_DIR}/security/enforcement.d/crowdsec.conf"
lua_cjson_51_dir() { printf '%s\n' "${CROWDSEC_RECONCILE_ROOT}/cjson"; }
_upgrade_nginx_reconcile_crowdsec_lua
grep -Fq "lua_package_cpath '${CROWDSEC_RECONCILE_ROOT}/cjson/?.so;;';" \
    "${LNMP_NGINX_CONF_DIR}/security/enforcement.d/crowdsec.conf" \
    || fail 'CrowdSec Lua cjson path was not reconciled'
unset LNMP_NGINX_CONF_DIR CROWDSEC_BOUNCER_CONFIG

# Exercise selection semantics without touching services or downloading builds.
declare -A TEST_STATUS=()
for component in "${UPGRADE_COMPONENTS[@]}"; do
    TEST_STATUS[$component]=CURRENT
done
TEST_STATUS[nginx]=OUTDATED
TEST_STATUS[php]=REVIEW
TEST_STATUS[redis]=AHEAD
TEST_STATUS[memcached]=MISSING
_upgrade_component_status() { printf '%s' "${TEST_STATUS[$1]}"; }
check_root() { return 0; }
_upgrade_init_log() { LOG_FILE="${TEST_TMP}/apply.log"; : > "$LOG_FILE"; }
_upgrade_require_commands() { return 0; }
_upgrade_load_build_libraries() {
    LOADED_TARGET="$INSTALL_TARGET"
    # shellcheck disable=SC2031  # The negative gate test mutates this variable only in an isolated subshell.
    LOADED_OS_SAFE="$LNMP_UPGRADE_OS_SAFE_COMPONENTS"
}
upgrade_plan() { return 0; }
_upgrade_preflight_components() { return 0; }
LNMP_UPGRADE_CLEAN_SOURCES=n
LNMP_UPGRADE_BUILD_MEMORY_MB=4096
LNMP_UPGRADE_BACKUP_DIR="${TEST_TMP}/apply-backups"
flock() { return 0; }
LNMP_UPGRADE_LOCK_FILE="${TEST_TMP}/upgrade.lock"
APPLIED=()
_upgrade_one() { APPLIED+=("$1"); }

upgrade_apply outdated >/dev/null
assert_eq 'nginx' "${APPLIED[*]}" 'outdated selection excludes REVIEW/AHEAD/MISSING'
assert_eq 'nginx' "$LOADED_TARGET" 'Nginx-only architecture target'

APPLIED=()
upgrade_apply php >/dev/null
assert_eq 'php' "${APPLIED[*]}" 'explicit REVIEW selection'
assert_eq 'php' "$LOADED_TARGET" 'PHP-only upgrade architecture target'

APPLIED=()
upgrade_apply nginx php >/dev/null
assert_eq 'nginx php' "${APPLIED[*]}" 'combined Nginx/PHP selection'
assert_eq 1 "$LOADED_OS_SAFE" \
    'combined Nginx/PHP selection remains architecture and legacy-OS safe'

set +e
(upgrade_apply redis >/dev/null 2>&1)
rc=$?
set -e
assert_eq 64 "$rc" 'AHEAD selection exit code'

set +e
(upgrade_apply memcached >/dev/null 2>&1)
rc=$?
set -e
assert_eq 64 "$rc" 'MISSING selection exit code'

for component in "${UPGRADE_COMPONENTS[@]}"; do
    TEST_STATUS[$component]=CURRENT
done
TEST_STATUS[php]=REVIEW
APPLIED=()
upgrade_apply outdated >/dev/null
assert_eq '' "${APPLIED[*]}" 'outdated does not implicitly approve REVIEW'
unset LNMP_UPGRADE_BUILD_MEMORY_MB

complete() { :; }
source "${REPO_DIR}/conf/bash_completion_lnmp"
unset -f complete
COMP_WORDS=(lnmp upgrade '')
COMP_CWORD=2
_lnmp_completion
[[ " ${COMPREPLY[*]} " = *' inspect '* && " ${COMPREPLY[*]} " = *' adopt '* \
    && " ${COMPREPLY[*]} " = *' cleanup '* ]] \
    || fail 'upgrade completion must expose inspect, adopt, and cleanup'
COMP_WORDS=(lnmp upgrade cleanup --)
COMP_CWORD=3
_lnmp_completion
assert_eq '--dry-run' "${COMPREPLY[*]}" 'cleanup option completion'

printf 'upgrade_test: PASS\n'
