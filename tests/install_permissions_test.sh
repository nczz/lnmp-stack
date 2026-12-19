#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT
chmod 0755 "$TEST_TMP"
TEST_PREFIX="$TEST_TMP/runtime"

# shellcheck source=../lib/common.sh
source "$REPO_DIR/lib/common.sh"
# shellcheck source=../lib/deps.sh
source "$REPO_DIR/lib/deps.sh"
# shellcheck source=../lib/nginx.sh
source "$REPO_DIR/lib/nginx.sh"
# shellcheck source=../lib/php.sh
source "$REPO_DIR/lib/php.sh"
export LOG_FILE="$TEST_TMP/install.log"

make() {
    if [[ " $* " == *' install '* ]]; then
        mkdir -p "$TEST_PREFIX/bin"
        cat > "$TEST_PREFIX/bin/runtime-probe" <<'PROBE'
#!/usr/bin/env bash
printf '%s\n' runtime-accessible
PROBE
        chmod 0755 "$TEST_PREFIX/bin/runtime-probe"
    fi
}

(
    umask 077
    _make_install_with_umask install
)

[[ $(stat -c '%a' "$TEST_PREFIX") = 755 ]] \
    || { printf 'FAIL: runtime prefix inherited restrictive umask\n' >&2; exit 1; }
[[ $(stat -c '%a' "$TEST_PREFIX/bin") = 755 ]] \
    || { printf 'FAIL: runtime bin directory inherited restrictive umask\n' >&2; exit 1; }
if (( EUID == 0 )); then
    [[ $(setpriv --reuid=65534 --regid=65534 --clear-groups \
        "$TEST_PREFIX/bin/runtime-probe") = runtime-accessible ]] \
        || { printf 'FAIL: unprivileged runtime consumer cannot execute installed tool\n' >&2; exit 1; }
else
    [[ $($TEST_PREFIX/bin/runtime-probe) = runtime-accessible ]] \
        || { printf 'FAIL: installed runtime tool is not executable\n' >&2; exit 1; }
fi

install() {
    local arg
    local -a args=()
    for arg in "$@"; do
        case "$arg" in
            /home/*) arg="${TEST_TMP}${arg}" ;;
        esac
        args+=("$arg")
    done
    command install "${args[@]}"
}
_ensure_download_cache_directory() { :; }

(
    umask 077
    create_dirs
)

for dir in /home/wwwroot /home/wwwroot/default /home/wwwlogs; do
    [[ $(stat -c '%a' "${TEST_TMP}${dir}") = 755 ]] \
        || { printf 'FAIL: service directory inherited restrictive umask: %s\n' "$dir" >&2; exit 1; }
done
unset -f install _ensure_download_cache_directory
default_dir="$TEST_TMP/default-site"
install -d -m 0755 "$default_dir"
(
    umask 077
    _write_default_index "$default_dir"
)
[[ $(stat -c '%a' "$default_dir/index.html") = 644 ]] \
    || { printf 'FAIL: default site content inherited restrictive umask\n' >&2; exit 1; }
if (( EUID == 0 )); then
    setpriv --reuid=65534 --regid=65534 --clear-groups \
        cat "$default_dir/index.html" >/dev/null \
        || { printf 'FAIL: unprivileged web worker cannot read default site\n' >&2; exit 1; }
else
    cat "$default_dir/index.html" >/dev/null
fi

php_capability_args=()
_append_php_baseline_configure_args php_capability_args
for required_arg in --enable-ftp --enable-soap --enable-sockets; do
    printf '%s\n' "${php_capability_args[@]}" | grep -Fxq -- "$required_arg" \
        || { printf 'FAIL: PHP baseline capability missing: %s\n' "$required_arg" >&2; exit 1; }
done

printf 'install_permissions_test: PASS\n'
