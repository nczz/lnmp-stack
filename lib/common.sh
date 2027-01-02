#!/usr/bin/env bash
# lib/common.sh — Common utility functions

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

# shellcheck disable=SC2034  # Repository root is consumed by sourced component libraries.
cur_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LNMP_SOURCE_CACHE_ROOT="${LNMP_SOURCE_CACHE_ROOT:-/var/cache/lnmp/src}"
LOG_FILE="/root/lnmp-install.log"

log_info()  { echo -e "${CYAN}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*" | tee -a "$LOG_FILE"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; echo -e "${RED}[ERROR]${NC} $*" >> "$LOG_FILE" 2>/dev/null || true; }
die()       { log_err "$*"; _die_resume_hint; exit 1; }

###############################################################################
# Non-interactive / automation support
#
# These helpers let every lnmp subcommand run cleanly under an AI agent, CI,
# cloud-init or `ssh host 'cmd'` (no TTY) while behaving exactly as before for
# a human at an interactive terminal.
#
# Standard exit codes follow sysexits(3) so callers (agents, CI) can branch on
# failure type instead of parsing text:
#   EX_USAGE (64)        missing/invalid argument in non-interactive mode
#   EX_UNAVAILABLE (69)  a required dependency/service is missing
#   EX_TEMPFAIL (75)     transient failure, safe to retry later
###############################################################################

# Exported so sourcing scripts (and the subcommands they spawn) share the codes.
export EX_OK=0
export EX_USAGE=64
export EX_UNAVAILABLE=69
export EX_TEMPFAIL=75

# is_interactive — true only when it is safe to prompt the user.
# Interactive requires BOTH:
#   1. stdin is a real terminal ([[ -t 0 ]])
#   2. the operator has NOT requested non-interactive mode
#
# Non-interactive is forced when any of these is set:
#   NONINTERACTIVE=1 | LNMP_ASSUME_YES=1 | Auto_Install='y' (from lnmp.conf)
#
# Rationale (verified): [[ -t 0 ]] alone is unreliable for CI/agent runs where
# stdin may be neither a TTY nor a pipe; an explicit flag/env is the robust
# complement. See sysexits(3) and common shell automation guidance.
is_interactive() {
    [[ "${NONINTERACTIVE:-}" = "1" ]] && return 1
    [[ "${LNMP_ASSUME_YES:-}" = "1" ]] && return 1
    [[ "${Auto_Install:-n}" =~ ^[Yy]$ ]] && return 1
    [[ -t 0 ]]
}

# die_code <exit_code> <message...> — like die() but with an explicit sysexits code.
die_code() {
    local code="$1"; shift
    log_err "$*"
    _die_resume_hint
    exit "$code"
}

# validate_domain <domain> — accept DNS names safe for nginx/acme file/config use.
# HTTP-01 webroot issuance does not support wildcard names, so only ordinary
# ASCII/punycode labels are accepted.
validate_domain() {
    local domain="$1"
    [[ -n "$domain" ]] || die_code "$EX_USAGE" "Domain cannot be empty."
    [[ ${#domain} -le 253 ]] || die_code "$EX_USAGE" "Invalid domain '${domain}': too long."
    [[ "$domain" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
        || die_code "$EX_USAGE" "Invalid domain '${domain}'. Use an ASCII/punycode DNS name."
}

validate_domain_list() {
    local domain
    for domain in "$@"; do
        validate_domain "$domain"
    done
}

# Certificate SANs may use a single left-most wildcard with DNS-01. Primary
# vhost/file names still use validate_domain() and therefore remain ordinary.
validate_certificate_domain() {
    local domain="$1"
    if [[ "$domain" == \*.* ]]; then
        [[ ${#domain} -le 253 ]] \
            || die_code "$EX_USAGE" "Invalid certificate domain '${domain}': too long."
        validate_domain "${domain#*.}"
        return 0
    fi
    validate_domain "$domain"
}

validate_certificate_domain_list() {
    local domain
    for domain in "$@"; do
        validate_certificate_domain "$domain"
    done
}

# vhost_names_from_file <file> — emit unique server_name values from every
# server block, including declarations split across multiple lines.
vhost_names_from_file() {
    local file="$1"
    [[ -f "$file" && ! -L "$file" ]] || {
        printf 'Vhost configuration must be a regular, non-symlink file: %s\n' "$file" >&2
        return "$EX_UNAVAILABLE"
    }

    awk '
        {
            line = $0
            sub(/[[:space:]]*#.*/, "", line)
            if (!collecting) {
                if (line !~ /^[[:space:]]*server_name([[:space:]]|$)/) next
                sub(/^[[:space:]]*server_name/, "", line)
                collecting = 1
            }
            count = split(line, fields, /[[:space:]]+/)
            for (i = 1; i <= count; i++) {
                name = fields[i]
                if (name == "") continue
                complete = name ~ /;$/
                sub(/;$/, "", name)
                if (name != "" && !seen[name]++) print name
                if (complete) {
                    collecting = 0
                    complete = 0
                    break
                }
            }
        }
        END {
            if (collecting) exit 2
        }
    ' "$file"
}

validate_dns_provider() {
    case "$1" in
        dns_cf|dns_aws|dns_ali|dns_dp) return 0 ;;
        *)
            die_code "$EX_USAGE" \
                "Unsupported DNS provider '$1'. Use one of: dns_cf, dns_aws, dns_ali, dns_dp."
            ;;
    esac
}

validate_private_file() {
    local kind="$1" path="$2" mode
    validate_abs_path "$kind" "$path"
    [[ -f "$path" && ! -L "$path" && -r "$path" ]] \
        || die_code "$EX_USAGE" "${kind^} must be a readable regular file, not a symlink: ${path}"
    [[ -O "$path" ]] \
        || die_code "$EX_USAGE" "${kind^} must be owned by the current operator: ${path}"
    if ! mode=$(stat -c '%a' "$path" 2>/dev/null); then
        mode=$(stat -f '%Lp' "$path" 2>/dev/null) \
            || die_code "$EX_USAGE" "Cannot inspect ${kind} permissions: ${path}"
    fi
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] \
        || die_code "$EX_USAGE" "Invalid ${kind} permissions on ${path}: ${mode}"
    (( (8#$mode & 077) == 0 )) \
        || die_code "$EX_USAGE" "${kind^} must not be accessible by group or others: ${path} (mode ${mode})."
}

# _snapshot_regular_file KIND SOURCE DESTINATION FORBIDDEN_MODE — copy a
# current-EUID-owned regular file through validated descriptors.  FORBIDDEN_MODE
# is an octal mask of source permission bits that must not be set.
_snapshot_regular_file() {
    local kind="$1" source="$2" destination="$3" forbidden_mode="$4" result

    result=$(python3 - "$source" "$destination" "$forbidden_mode" 2>/dev/null <<'PY'
import os
import stat
import sys

source, destination, forbidden_mode = sys.argv[1:4]
source_fd = None
destination_fd = None
destination_created = False
success = False

try:
    source_fd = os.open(
        source,
        os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0),
    )
    source_stat = os.fstat(source_fd)
    if not stat.S_ISREG(source_stat.st_mode):
        raise OSError("source is not a regular file")
    if source_stat.st_uid != os.geteuid():
        raise OSError("source is not owned by the current effective user")
    if source_stat.st_mode & int(forbidden_mode, 8):
        raise OSError("source permissions are too broad")

    destination_fd = os.open(
        destination,
        os.O_WRONLY
        | os.O_CREAT
        | os.O_EXCL
        | os.O_NOFOLLOW
        | getattr(os, "O_CLOEXEC", 0),
        0o600,
    )
    destination_created = True
    os.fchmod(destination_fd, 0o600)

    while True:
        chunk = os.read(source_fd, 1024 * 1024)
        if not chunk:
            break
        view = memoryview(chunk)
        while view:
            written = os.write(destination_fd, view)
            if written == 0:
                raise OSError("short write while copying snapshot")
            view = view[written:]
    success = True
except BaseException:
    pass
finally:
    if destination_fd is not None:
        try:
            os.close(destination_fd)
        except OSError:
            success = False
    if source_fd is not None:
        try:
            os.close(source_fd)
        except OSError:
            success = False
    if not success and destination_created:
        try:
            os.unlink(destination)
        except OSError:
            pass

if success:
    print("success")
PY
    ) || result=
    if [[ "$result" = success ]]; then
        return 0
    fi
    printf 'Cannot create protected %s snapshot: %s\n' "$kind" "$destination" >&2
    return "$EX_USAGE"
}

# snapshot_private_file KIND SOURCE DESTINATION — take a race-resistant copy of
# a private regular file. Validation is performed on the same descriptor that
# is copied, and the destination must not already exist.
snapshot_private_file() {
    _snapshot_regular_file "$1" "$2" "$3" 077
}

# snapshot_owned_file KIND SOURCE DESTINATION — take a race-resistant copy of
# a current-EUID-owned regular file that is not group- or other-writable.
# Group and other read bits are allowed; the destination is always mode 0600.
snapshot_owned_file() {
    _snapshot_regular_file "$1" "$2" "$3" 022
}

validate_mysql_name() {
    local kind="$1" value="$2"
    [[ "$value" =~ ^[A-Za-z0-9_]{1,64}$ ]] \
        || die_code "$EX_USAGE" "Invalid ${kind} '${value}'. Use 1-64 characters: letters, numbers, underscore."
}

sql_escape_string() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\'/\'\'}
    printf '%s' "$value"
}

validate_abs_path() {
    local kind="$1" path="$2"
    [[ "$path" =~ ^/[A-Za-z0-9._~+@%/=-]+$ ]] \
        || die_code "$EX_USAGE" "Invalid ${kind} '${path}'. Use an absolute path without spaces or shell/nginx metacharacters."
}

# Print resume hint when installation fails
_die_resume_hint() {
    [[ -n "${INSTALL_TARGET:-}" ]] || return 0
    [[ -f "${_PROGRESS_FILE:-}" ]] || return 0
    echo ""
    log_info "After fixing the issue, resume with:"
    echo "  sudo ./install.sh --resume ${INSTALL_TARGET}"
}

# Wait for apt/dpkg lock before running apt commands
wait_apt_lock() {
    while fuser /var/lib/dpkg/lock-frontend &>/dev/null 2>&1; do
        log_info "Waiting for apt lock..."
        sleep 3
    done
}

check_root() {
    [[ $EUID -eq 0 ]] || die "This script must be run as root"
}

_validate_download_cache_directory() {
    local directory="$1" allow_sticky="${2:-n}" require_current="${3:-n}" mode owner

    [[ -d "$directory" && ! -L "$directory" ]] \
        || die "Source cache path must contain only protected directories, not symlinks: ${directory}"
    if ! mode=$(stat -c '%a' "$directory" 2>/dev/null) \
            || ! owner=$(stat -c '%u' "$directory" 2>/dev/null); then
        mode=$(stat -f '%Lp' "$directory" 2>/dev/null) \
            || die "Cannot inspect source cache path permissions: ${directory}"
        owner=$(stat -f '%u' "$directory" 2>/dev/null) \
            || die "Cannot inspect source cache path owner: ${directory}"
    fi
    [[ "$mode" =~ ^[0-7]{3,4}$ && "$owner" =~ ^[0-9]+$ ]] \
        || die "Invalid source cache path metadata on ${directory}"
    if [[ "$require_current" = y ]]; then
        (( owner == EUID )) \
            || die "Source cache directory must be owned by the current operator: ${directory}"
    else
        (( owner == 0 || owner == EUID )) \
            || die "Source cache ancestry must be owned by root or the current operator: ${directory}"
    fi
    if (( (8#$mode & 022) != 0 )); then
        [[ "$allow_sticky" = y ]] && (( owner == 0 && (8#$mode & 01000) != 0 )) \
            || die "Source cache path must not be writable by group or others: ${directory} (mode ${mode})"
    fi
}

_ensure_download_cache_directory() {
    local directory="$1" current=/ component candidate allow_sticky
    local -a components=()
    [[ "$directory" =~ ^/([A-Za-z0-9._+@%=-]+/)*[A-Za-z0-9._+@%=-]+$ ]] \
        || die "Invalid absolute source cache path: ${directory}"
    IFS=/ read -r -a components <<< "${directory#/}"
    _validate_download_cache_directory / y n
    for component in "${components[@]}"; do
        [[ -n "$component" && "$component" != . && "$component" != .. ]] \
            || die "Invalid source cache path component: ${directory}"
        candidate="${current%/}/${component}"
        if [[ ! -e "$candidate" && ! -L "$candidate" ]]; then
            mkdir -m 0700 -- "$candidate" \
                || die "Cannot create protected source cache: ${candidate}"
        fi
        allow_sticky=y
        [[ "$candidate" = "$directory" ]] && allow_sticky=n
        if [[ "$candidate" = "$directory" ]]; then
            _validate_download_cache_directory "$candidate" "$allow_sticky" y
        else
            _validate_download_cache_directory "$candidate" "$allow_sticky" n
        fi
        current="$candidate"
    done
}

# Download an HTTPS source artifact and require a pinned SHA-256 digest.
# Usage: download_src "Name" "URL" "sha256" ["accept/media-type"]
download_src() {
    local name="$1" url="$2" sha256="${3:-}" accept="${4:-}"
    local filename cache_dir cache_ref dest display_dest mode cache_fd rc
    local -a wget_args=(--https-only --progress=dot:giga --prefer-family=IPv4 -T 120 -t 1)

    [[ "$url" == https://* ]] || die "Refusing non-HTTPS source for ${name}: ${url}"
    [[ "$sha256" =~ ^[0-9a-fA-F]{64}$ ]] || die "Missing or invalid SHA-256 for ${name}"
    [[ -z "$accept" || "$accept" =~ ^[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+$ ]] \
        || die "Invalid HTTP Accept media type for ${name}"
    [[ -z "$accept" ]] || wget_args+=( "--header=Accept: ${accept}" )

    filename="$(basename "${url%%\?*}")"
    [[ -n "$filename" && "$filename" != "." && "$filename" != ".." ]] \
        || die "Cannot determine a safe cache filename for ${name}"
    cache_dir="$LNMP_SOURCE_CACHE_ROOT"
    display_dest="${cache_dir}/${filename}"

    _ensure_download_cache_directory "$cache_dir"
    exec {cache_fd}<"$cache_dir" || die "Cannot open protected source cache: ${cache_dir}"
    cache_ref="/proc/${BASHPID}/fd/${cache_fd}"
    [[ -d "$cache_ref" ]] || die "Cannot bind protected source cache descriptor: ${cache_dir}"
    dest="${cache_ref}/${filename}"

    if [[ -e "$dest" || -L "$dest" ]]; then
        [[ -f "$dest" && ! -L "$dest" && -O "$dest" ]] \
            || die "Refusing unsafe cached destination for ${name}: ${display_dest}"
        if ! mode=$(stat -c '%a' "$dest" 2>/dev/null); then
            mode=$(stat -f '%Lp' "$dest" 2>/dev/null) \
                || die "Cannot inspect cached destination permissions: ${display_dest}"
        fi
        [[ "$mode" =~ ^[0-7]{3,4}$ ]] \
            || die "Invalid cached destination permissions on ${display_dest}: ${mode}"
        (( (8#$mode & 022) == 0 )) \
            || die "Cached destination must not be writable by group or others: ${display_dest} (mode ${mode})"
        if verify_sha256 "$dest" "$sha256"; then
            exec {cache_fd}<&-
            log_info "${name}: ${filename} [verified cache]"
            return 0
        fi
        log_warn "${name}: removing cached file with invalid checksum."
        rm -f -- "$dest" || die "Cannot remove invalid cached destination for ${name}: ${display_dest}"
    fi

    log_info "Downloading ${name} from ${url} ..."
    if (
        local partial i delay wget_rc attempts=4
        partial=''
        cleanup_partial() {
            [[ -z "$partial" ]] || rm -f -- "$partial"
        }
        trap cleanup_partial EXIT
        trap 'cleanup_partial; exit 130' INT
        trap 'cleanup_partial; exit 143' TERM

        partial=$(mktemp "${cache_ref}/.${filename}.part.XXXXXXXX") || exit 1
        for ((i = 1; i <= attempts; i++)); do
            wget "${wget_args[@]}" --continue -O "$partial" "$url" 2>&1 | tee -a "$LOG_FILE"
            wget_rc=${PIPESTATUS[0]}
            if (( wget_rc == 0 )); then
                if verify_sha256 "$partial" "$sha256"; then
                    mv -f -- "$partial" "$dest" || exit 1
                    partial=''
                    exit 0
                fi
                log_err "Checksum mismatch: ${name}"
                : > "$partial" || exit 1
            fi
            if (( i < attempts )); then
                delay=$((i * i * 5))
                log_warn "Download attempt ${i}/${attempts} failed for ${name}; retrying in ${delay}s."
                sleep "$delay"
            fi
        done
        exit 1
    ); then
        rc=0
    else
        rc=$?
    fi
    exec {cache_fd}<&-
    if (( rc == 0 )); then
        log_ok "${name} downloaded and verified."
        return 0
    fi
    (( rc == 130 || rc == 143 )) && return "$rc"
    die "Failed to download and verify ${name}"
}

verify_sha256() {
    local file="$1" expected="${2,,}" actual
    actual=$(sha256sum "$file" 2>/dev/null) || return 1
    actual="${actual%%[[:space:]]*}"
    [[ "${actual,,}" = "$expected" ]]
}

# Query Composer without inheriting a terminal. Composer prompts when root owns
# an interactive stdin, even for --version, so every caller must use this path.
composer_version() {
    local php_bin="${COMPOSER_PHP_BIN:-/usr/local/php/bin/php}"
    local composer_bin="${COMPOSER_BIN:-/usr/local/bin/composer}"
    local output version rc

    [[ -x "$php_bin" && -x "$composer_bin" ]] || return 127
    if output=$(COMPOSER_ALLOW_SUPERUSER=1 timeout \
            --signal=TERM --kill-after=2s 10s \
            "$php_bin" "$composer_bin" \
            --version --no-ansi --no-interaction </dev/null 2>/dev/null); then
        version=$(printf '%s\n' "$output" | awk \
            '$1 == "Composer" && $2 == "version" { print $3; exit }')
        if [[ -n "$version" ]]; then
            printf '%s' "$version"
            return 0
        fi
        printf '[WARN] Composer returned an unrecognized version response.\n' >&2
        return 1
    else
        rc=$?
        if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
            printf '[WARN] Composer version probe timed out after 10 seconds.\n' >&2
        else
            printf '[WARN] Composer version probe failed with exit code %s.\n' "$rc" >&2
        fi
        return "$rc"
    fi
}

# Nginx may not expose process titles under containers/emulation. Workers keep
# the master's TCP listen sockets; cache manager/loader helpers close them.
_nginx_worker_children() {
    local master="$1" proc_root="${2:-/proc}" pid inode target children net_file fd
    local net_root="${proc_root}/${master}/net"
    local children_file="${proc_root}/${master}/task/${master}/children"
    local -A listening_sockets=()
    [[ -r "$children_file" ]] || return 1
    for net_file in "${net_root}/tcp" "${net_root}/tcp6"; do
        [[ -r "$net_file" ]] || continue
        while read -r inode; do
            [[ "$inode" =~ ^[0-9]+$ ]] && listening_sockets["$inode"]=1
        done < <(awk 'NR > 1 && $4 == "0A" { print $10 }' "$net_file")
    done
    for net_file in "${net_root}/udp" "${net_root}/udp6"; do
        [[ -r "$net_file" ]] || continue
        while read -r inode; do
            [[ "$inode" =~ ^[0-9]+$ ]] && listening_sockets["$inode"]=1
        done < <(awk 'NR > 1 && $4 == "07" && $2 !~ /:0000$/ { print $10 }' "$net_file")
    done
    if [[ -r "${net_root}/unix" ]]; then
        while read -r inode; do
            [[ "$inode" =~ ^[0-9]+$ ]] && listening_sockets["$inode"]=1
        done < <(awk 'NR > 1 && $4 == "00010000" { print $7 }' "${net_root}/unix")
    fi
    (( ${#listening_sockets[@]} > 0 )) || return 1
    read -r children < "$children_file"
    for pid in $children; do
        [[ -d "${proc_root}/${pid}/fd" ]] || continue
        for fd in "${proc_root}/${pid}/fd/"*; do
            target=$(readlink "$fd" 2>/dev/null) || continue
            case "$target" in
                'socket:['*']')
                    inode="${target#socket:[}"
                    inode="${inode%]}"
                    if [[ -n "${listening_sockets[$inode]:-}" ]]; then
                        printf '%s ' "$pid"
                        break
                    fi
                    ;;
            esac
        done
    done
    return 0
}

# Reload Nginx and prove that the same systemd-owned master retained a new
# worker generation. Successful signal delivery alone does not prove workers
# accepted runtime initialization.
nginx_reload_wait() {
    local systemctl_bin="$1" service="${2:-nginx}" pid_file="${3:-}"
    local proc_root="${4:-/proc}" wait_seconds="${5:-15}"
    local master current before after pid deadline retry_at retried=0
    [[ "$wait_seconds" =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ -n "$pid_file" ]]; then
        [[ -s "$pid_file" ]] || return 1
        read -r master < "$pid_file"
    else
        master=$("$systemctl_bin" show --property MainPID --value "$service") || return 1
    fi
    [[ "$master" =~ ^[1-9][0-9]*$ && -d "${proc_root}/${master}" ]] || return 1
    before=" $(_nginx_worker_children "$master" "$proc_root") "
    "$systemctl_bin" reload "$service" || return 1
    deadline=$((SECONDS + wait_seconds))
    retry_at=$((SECONDS + 5))
    while (( SECONDS < deadline )); do
        "$systemctl_bin" is-active --quiet "$service" || return 1
        if [[ -n "$pid_file" ]]; then
            read -r current < "$pid_file" || return 1
        else
            current=$("$systemctl_bin" show --property MainPID --value "$service") || return 1
        fi
        [[ "$current" = "$master" ]] || return 1
        after=$(_nginx_worker_children "$master" "$proc_root") || return 1
        for pid in $after; do
            if [[ "$before" != *" ${pid} "* ]]; then
                sleep 1
                after=" $(_nginx_worker_children "$master" "$proc_root") "
                [[ "$after" == *" ${pid} "* ]] && return 0
            fi
        done
        if (( retried == 0 && SECONDS >= retry_at )); then
            "$systemctl_bin" reload "$service" || return 1
            retried=1
        fi
        sleep 1
    done
    printf 'Nginx reload did not produce a stable worker generation.\n' >&2
    return 1
}

lua_cjson_51_dir() {
    local module
    module=$(dpkg-query -L lua-cjson 2>/dev/null \
        | awk '/\/lua\/5\.1\/cjson\.so$/ { print; exit }') || return 1
    [[ -n "$module" && -f "$module" ]] || {
        printf 'The lua-cjson package does not provide a Lua 5.1 module.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    dirname "$module"
}


LNMP_STATE_DIR="${LNMP_STATE_DIR:-/var/lib/lnmp}"
LNMP_VERSION_STATE="${LNMP_VERSION_STATE:-${LNMP_STATE_DIR}/installed-versions}"

record_installed_version() {
    local key="$1" value="$2" tmp
    [[ "$key" =~ ^[A-Z0-9_]+$ ]] || die "Invalid version-state key: ${key}"
    [[ "$value" =~ ^[A-Za-z0-9._:+-]+$ ]] || die "Invalid version-state value for ${key}"

    mkdir -p "$LNMP_STATE_DIR"
    touch "$LNMP_VERSION_STATE"
    tmp="${LNMP_VERSION_STATE}.tmp.$$"
    grep -v "^${key}=" "$LNMP_VERSION_STATE" > "$tmp" || true
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$LNMP_VERSION_STATE"
}

read_installed_version() {
    local key="$1"
    [[ -r "$LNMP_VERSION_STATE" ]] || return 1
    grep "^${key}=" "$LNMP_VERSION_STATE" 2>/dev/null | tail -n 1 | cut -d= -f2-
}

remove_installed_version() {
    local key="$1" tmp
    [[ "$key" =~ ^[A-Z0-9_]+$ ]] || die "Invalid version-state key: ${key}"
    [[ -f "$LNMP_VERSION_STATE" ]] || return 0

    tmp="${LNMP_VERSION_STATE}.tmp.$$"
    grep -v "^${key}=" "$LNMP_VERSION_STATE" > "$tmp" || true
    chmod 0644 "$tmp"
    mv "$tmp" "$LNMP_VERSION_STATE"
}

# Extract tarball and cd into it
# Usage: tar_cd "filename.tar.gz" ["expected_dir_name"]
tar_cd() {
    local file="$1" dir="${2:-}"
    local src_dir="$LNMP_SOURCE_CACHE_ROOT"

    cd "$src_dir" || die "Cannot cd to ${src_dir}"

    [[ -n "$dir" && -d "$dir" ]] && rm -rf "$dir"

    case "$file" in
        *.tar.gz|*.tgz)   tar zxf "$file" ;;
        *.tar.bz2)        tar jxf "$file" ;;
        *.tar.xz)         tar Jxf "$file" ;;
        *)                 die "Unknown archive format: $file" ;;
    esac

    if [[ -n "$dir" ]]; then
        cd "$dir" || die "Cannot cd to ${dir}"
    else
        # Auto-detect extracted directory
        local extracted
        extracted="$(tar tf "$file" 2>/dev/null | head -1 | cut -d/ -f1)"
        if [[ -n "$extracted" && -d "$extracted" ]]; then
            cd "$extracted" || die "Cannot cd to extracted directory: ${extracted}"
        else
            die "Cannot cd to extracted directory: ${extracted:-unknown}"
        fi
    fi
}

# Run upstream installation with a predictable public runtime-directory umask.
# Keep the caller's umask unchanged so secret/config creation remains private.
_make_install_with_umask() {
    (umask 022; make "$@") 2>&1 | tee -a "$LOG_FILE"
    return "${PIPESTATUS[0]}"
}

# Compile and install with parallel make
make_install() {
    local jobs
    jobs=$(nproc 2>/dev/null || echo 1)

    make -j"$jobs" 2>&1 | tee -a "$LOG_FILE"
    local make_rc=${PIPESTATUS[0]}
    [[ $make_rc -eq 0 ]] || die "make failed (exit code: $make_rc)"

    local install_rc=0
    _make_install_with_umask install || install_rc=$?
    [[ $install_rc -eq 0 ]] || die "make install failed (exit code: $install_rc)"
}

# Create symlink if not exists
create_lib_link() {
    if [[ -d /usr/lib64 ]] && [[ ! -L /usr/lib64 ]]; then
        [[ -e /usr/lib64/libpcre.so ]] || ln -sf /usr/local/lib/libpcre.so.1 /usr/lib64/ 2>/dev/null
    fi
    ldconfig
}

# Print banner
print_banner() {
    echo "+---------------------------------------------------+"
    echo "|              LNMP Stack Installer                  |"
    echo "+---------------------------------------------------+"
}
