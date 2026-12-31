#!/usr/bin/env bash
# lib/cloudflare.sh — Optional Cloudflare edge integration.
# shellcheck disable=SC2154  # cur_dir is initialized by lib/common.sh.

CLOUDFLARE_IPS_V4_URL="${CLOUDFLARE_IPS_V4_URL:-https://www.cloudflare.com/ips-v4}"
CLOUDFLARE_IPS_V6_URL="${CLOUDFLARE_IPS_V6_URL:-https://www.cloudflare.com/ips-v6}"
CLOUDFLARE_CURL_BIN="${CLOUDFLARE_CURL_BIN:-curl}"
CLOUDFLARE_NGINX_BIN="${CLOUDFLARE_NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
CLOUDFLARE_SYSTEMCTL="${CLOUDFLARE_SYSTEMCTL:-systemctl}"
CLOUDFLARE_BACKUP_ROOT="${CLOUDFLARE_BACKUP_ROOT:-/var/backups/lnmp}"
CLOUDFLARE_REAL_IP_FILE="${CLOUDFLARE_REAL_IP_FILE:-${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}/security/edge.d/cloudflare-real-ip.conf}"

_cloudflare_fetch_cidrs() {
    local url="$1" output="$2"
    local -a curl_args=(
        -q --proto '=https' --tlsv1.2
        --fail --silent --show-error --location --max-redirs 2
        --connect-timeout 5 --max-time 20 --output "$output" "$url"
    )
    command -v "$CLOUDFLARE_CURL_BIN" >/dev/null 2>&1 || {
        printf 'curl is required for Cloudflare CIDR updates.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    if timeout --signal=TERM --kill-after=5s 30s \
            "$CLOUDFLARE_CURL_BIN" "${curl_args[@]}" </dev/null 2>/dev/null; then
        return 0
    fi
    timeout --signal=TERM --kill-after=5s 30s \
        "$CLOUDFLARE_CURL_BIN" --ipv4 "${curl_args[@]}" </dev/null
}

cloudflare_validate_cidrs() {
    local ipv4_file="$1" ipv6_file="$2"
    python3 - "$ipv4_file" "$ipv6_file" <<'PY' >/dev/null 2>&1 || {
import ipaddress, pathlib, sys

def load(path, version, minimum):
    raw = pathlib.Path(path).read_text(encoding="ascii").splitlines()
    values = [line.strip() for line in raw if line.strip()]
    if len(values) < minimum or len(values) != len(set(values)):
        raise ValueError("unexpected CIDR count")
    networks = [ipaddress.ip_network(value, strict=True) for value in values]
    if any(network.version != version or not network.is_global for network in networks):
        raise ValueError("invalid address family")
    if len(list(ipaddress.collapse_addresses(networks))) != len(networks):
        raise ValueError("overlapping CIDRs")

load(sys.argv[1], 4, 15)
load(sys.argv[2], 6, 7)
PY
        printf 'Cloudflare returned an invalid or incomplete CIDR list; no configuration changed.\n' >&2
        return "$EX_TEMPFAIL"
    }
}

cloudflare_render_real_ip() {
    local ipv4_file="$1" ipv6_file="$2" output="$3" cidr
    {
        printf '%s\n' '# Project-managed Cloudflare trusted proxy ranges.' \
            '# Source: https://www.cloudflare.com/ips/'
        while IFS= read -r cidr || [[ -n "$cidr" ]]; do
            [[ -z "$cidr" ]] || printf 'set_real_ip_from %s;\n' "$cidr"
        done < "$ipv4_file"
        while IFS= read -r cidr || [[ -n "$cidr" ]]; do
            [[ -z "$cidr" ]] || printf 'set_real_ip_from %s;\n' "$cidr"
        done < "$ipv6_file"
        printf '%s\n' 'real_ip_header CF-Connecting-IP;' 'real_ip_recursive off;'
    } > "$output"
    chmod 0644 "$output"
}

_cloudflare_restore_real_ip() {
    local target="$1" backup="$2" nginx_bin="$3" systemctl_bin="$4" backup_dir="$5"
    if [[ "$backup" = ABSENT ]]; then
        if ! rm -f -- "$target"; then
            printf 'rollback-failed\n' > "${backup_dir}/status"
            printf 'Cloudflare real-IP rollback failed. Backup: %s\n' "$backup_dir" >&2
            return 1
        fi
    elif ! cp -p -- "$backup" "$target"; then
        printf 'rollback-failed\n' > "${backup_dir}/status"
        printf 'Cloudflare real-IP rollback failed. Backup: %s\n' "$backup_dir" >&2
        return 1
    fi
    if "$nginx_bin" -t >/dev/null 2>&1 \
            && nginx_reload_wait "$systemctl_bin"; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        printf 'Cloudflare real-IP update rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    printf 'Cloudflare real-IP rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

cloudflare_real_ip_update() (
    local target="$CLOUDFLARE_REAL_IP_FILE" target_dir ipv4_tmp='' ipv6_tmp='' rendered=''
    local backup_dir='' backup=ABSENT rc=0 mutation=0 committed=0 rollback_rc=0 state
    local -a proxy_states=()
    target_dir=$(dirname "$target")
    vhost_security_require_edge_ready || return $?
    [[ -x "$CLOUDFLARE_NGINX_BIN" ]] || return "$EX_UNAVAILABLE"
    [[ ! -L "$target_dir" && ! -L "$target" ]] || {
        printf 'Refusing symlinked Cloudflare real-IP target.\n' >&2
        return "$EX_USAGE"
    }
    if [[ -e "${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}" \
            || -L "${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}" ]]; then
        [[ -d "${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}" \
            && ! -L "${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}" ]] \
            || return "$EX_USAGE"
        shopt -s nullglob
        proxy_states=("${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}"/*.listener)
        for state in "${proxy_states[@]}"; do
            [[ -f "$state" && ! -L "$state" ]] || return "$EX_USAGE"
        done
    fi
    if (( ${#proxy_states[@]} > 0 )); then
        [[ -f "${CLOUDFLARE_PROXY_RULES_FILE:-/etc/lnmp/cloudflare-proxy.nft}" \
            && ! -L "${CLOUDFLARE_PROXY_RULES_FILE:-/etc/lnmp/cloudflare-proxy.nft}" \
            && -f "${CLOUDFLARE_PROXY_SERVICE:-/etc/systemd/system/lnmp-cloudflare-proxy.service}" \
            && ! -L "${CLOUDFLARE_PROXY_SERVICE:-/etc/systemd/system/lnmp-cloudflare-proxy.service}" \
            && -f "${CLOUDFLARE_PROXY_LIVE_SNAPSHOT:-${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}/live.rules}" \
            && ! -L "${CLOUDFLARE_PROXY_LIVE_SNAPSHOT:-${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}/live.rules}" ]] \
            || return "$EX_UNAVAILABLE"
    fi
    "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx || return "$EX_UNAVAILABLE"
    "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 || return 1
    install -d -m 0755 "$target_dir" || return 1
    ipv4_tmp=$(mktemp) || return 1
    ipv6_tmp=$(mktemp) || { rm -f -- "$ipv4_tmp"; return 1; }
    rendered=$(mktemp "${target_dir}/.cloudflare-real-ip.XXXXXX") \
        || { rm -f -- "$ipv4_tmp" "$ipv6_tmp"; return 1; }
    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _cloudflare_real_ip_exit() {
        local exit_code=$?
        trap - EXIT INT TERM
        rm -f -- "$ipv4_tmp" "$ipv6_tmp" "$rendered"
        if (( mutation != 0 && committed == 0 )); then
            _cloudflare_restore_real_ip "$target" "$backup" "$CLOUDFLARE_NGINX_BIN" \
                "$CLOUDFLARE_SYSTEMCTL" "$backup_dir" || rollback_rc=$?
            if (( ${#proxy_states[@]} > 0 )); then
                _cloudflare_proxy_apply "${proxy_states[@]}" >/dev/null 2>&1 \
                    && _cloudflare_proxy_persist "${proxy_states[@]}" >/dev/null 2>&1 \
                    || rollback_rc=1
            fi
            if (( rollback_rc != 0 )); then
                printf 'rollback-failed\n' > "${backup_dir}/status"
                exit_code=$EX_TEMPFAIL
            fi
        fi
        exit "$exit_code"
    }
    trap _cloudflare_real_ip_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    _cloudflare_fetch_cidrs "$CLOUDFLARE_IPS_V4_URL" "$ipv4_tmp" || rc=$?
    if (( rc == 0 )); then _cloudflare_fetch_cidrs "$CLOUDFLARE_IPS_V6_URL" "$ipv6_tmp" || rc=$?; fi
    if (( rc == 0 )); then cloudflare_validate_cidrs "$ipv4_tmp" "$ipv6_tmp" || rc=$?; fi
    if (( rc == 0 )); then cloudflare_render_real_ip "$ipv4_tmp" "$ipv6_tmp" "$rendered" || rc=$?; fi
    (( rc == 0 )) || return "$rc"
    if [[ -f "$target" ]] && cmp -s -- "$target" "$rendered" \
            && (( ${#proxy_states[@]} == 0 )); then
        printf 'Cloudflare real-IP ranges are already current.\n'
        return 0
    fi
    install -d -m 0700 "$CLOUDFLARE_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CLOUDFLARE_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-cloudflare-real-ip-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    if [[ -f "$target" ]]; then
        backup="${backup_dir}/cloudflare-real-ip.conf"
        if ! cp -p -- "$target" "$backup"; then
            printf 'failed\n' > "${backup_dir}/status"
            return 1
        fi
    fi
    printf '%s\t%s\n' "$backup" "$target" > "${backup_dir}/manifest"
    chmod 0600 "${backup_dir}/manifest"
    mutation=1
    mv -- "$rendered" "$target" \
        && "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 \
        && nginx_reload_wait "$CLOUDFLARE_SYSTEMCTL" \
        || return "$EX_TEMPFAIL"
    if (( ${#proxy_states[@]} > 0 )); then
        _cloudflare_proxy_apply "${proxy_states[@]}" \
            && _cloudflare_proxy_persist "${proxy_states[@]}" \
            || return "$EX_TEMPFAIL"
    fi
    printf 'completed\n' > "${backup_dir}/status"
    committed=1
    printf 'Cloudflare real-IP ranges updated.\nBackup: %s\n' "$backup_dir"
)

cloudflare_real_ip_status() {
    if [[ ! -f "$CLOUDFLARE_REAL_IP_FILE" ]]; then
        printf 'Cloudflare real-IP: disabled\n'
        return 0
    fi
    printf 'Cloudflare real-IP: enabled\nTrusted ranges: %s\n' \
        "$(grep -c '^set_real_ip_from ' "$CLOUDFLARE_REAL_IP_FILE")"
}

cloudflare_real_ip_inspect() {
    [[ -f "$CLOUDFLARE_REAL_IP_FILE" && ! -L "$CLOUDFLARE_REAL_IP_FILE" ]] \
        || return "$EX_UNAVAILABLE"
    grep -Fqx 'real_ip_header CF-Connecting-IP;' "$CLOUDFLARE_REAL_IP_FILE" || return 1
    grep -Fqx 'real_ip_recursive off;' "$CLOUDFLARE_REAL_IP_FILE" || return 1
    # Without a trusted range Nginx ignores the header and keeps the proxy address.
    grep -q '^set_real_ip_from ' "$CLOUDFLARE_REAL_IP_FILE" || return 1
    "$CLOUDFLARE_NGINX_BIN" -t || return 1
    "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx || return "$EX_UNAVAILABLE"
}

CLOUDFLARE_AOP_DIR="${CLOUDFLARE_AOP_DIR:-/etc/lnmp/cloudflare/aop}"
CLOUDFLARE_VHOST_DIR="${CLOUDFLARE_VHOST_DIR:-${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}/vhost}"
CLOUDFLARE_OPENSSL_BIN="${CLOUDFLARE_OPENSSL_BIN:-openssl}"

cloudflare_validate_aop_ca() {
    local source="$1"
    [[ -f "$source" && ! -L "$source" ]] || {
        printf 'AOP CA must be a regular, non-symlink file: %s\n' "$source" >&2
        return "$EX_USAGE"
    }
    if ! "$CLOUDFLARE_OPENSSL_BIN" x509 -in "$source" -noout \
            -checkend 2592000 >/dev/null 2>&1; then
        printf 'AOP CA is invalid, expires within 30 days, or is not a CA certificate.\n' >&2
        return "$EX_USAGE"
    fi
    if ! "$CLOUDFLARE_OPENSSL_BIN" x509 -in "$source" -noout -text 2>/dev/null \
            | grep -Fq 'CA:TRUE'; then
        printf 'AOP CA is invalid, expires within 30 days, or is not a CA certificate.\n' >&2
        return "$EX_USAGE"
    fi
}

_cloudflare_render_aop_vhost() {
    local action="$1" domain="$2" ca_path="$3" source="$4" output="$5"
    python3 - "$action" "$domain" "$ca_path" "$source" "$output" <<'PY' || return $?
import pathlib, re, sys
action, domain, ca_path, source, output = sys.argv[1:]
text = pathlib.Path(source).read_text(encoding="utf-8")
begin = "    # BEGIN LNMP CLOUDFLARE AOP"
end = "    # END LNMP CLOUDFLARE AOP"
if action == "disable":
    pattern = re.compile(
        r"(?m)^    # BEGIN LNMP CLOUDFLARE AOP\n"
        r"    ssl_client_certificate [^;\n]+;\n"
        r"    ssl_verify_client on;\n"
        r"    # END LNMP CLOUDFLARE AOP\n"
    )
    updated, count = pattern.subn("", text)
    if count != 1:
        raise SystemExit(64)
else:
    if begin in text or end in text:
        raise SystemExit(64)
    lines = text.splitlines(keepends=True)
    blocks = []
    start = None
    depth = 0
    for index, line in enumerate(lines):
        code = line.split("#", 1)[0]
        if start is None and re.match(r"^\s*server\s*\{", code):
            start = index
            depth = 0
        if start is not None:
            depth += code.count("{") - code.count("}")
            if depth == 0:
                blocks.append((start, index))
                start = None
    matches = []
    for first, last in blocks:
        block = "".join(lines[first:last + 1])
        names = []
        for value in re.findall(r"(?m)^\s*server_name\s+([^;]+);", block):
            names.extend(value.split())
        tls = any(
            re.search(r"\b443\b", value) and re.search(r"\bssl\b", value)
            for value in re.findall(r"(?m)^\s*listen\s+([^;]+);", block)
        )
        if tls and domain in names:
            matches.append((first, last))
    if len(matches) != 1:
        raise SystemExit(64)
    _, closing = matches[0]
    stanza = (
        f"{begin}\n"
        f"    ssl_client_certificate {ca_path};\n"
        "    ssl_verify_client on;\n"
        f"{end}\n"
    )
    lines.insert(closing, stanza)
    updated = "".join(lines)
pathlib.Path(output).write_text(updated, encoding="utf-8")
PY
}

_cloudflare_restore_aop() {
    local vhost="$1" vhost_backup="$2" ca_target="$3" ca_backup="$4" backup_dir="$5"
    if ! cp -p -- "$vhost_backup" "$vhost"; then
        printf 'rollback-failed\n' > "${backup_dir}/status"
        printf 'Cloudflare AOP rollback failed. Backup: %s\n' "$backup_dir" >&2
        return 1
    fi
    if [[ "$ca_backup" = ABSENT ]]; then
        if ! rm -f -- "$ca_target"; then
            printf 'rollback-failed\n' > "${backup_dir}/status"
            printf 'Cloudflare AOP rollback failed. Backup: %s\n' "$backup_dir" >&2
            return 1
        fi
    elif ! cp -p -- "$ca_backup" "$ca_target"; then
        printf 'rollback-failed\n' > "${backup_dir}/status"
        printf 'Cloudflare AOP rollback failed. Backup: %s\n' "$backup_dir" >&2
        return 1
    fi
    if "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 \
            && nginx_reload_wait "$CLOUDFLARE_SYSTEMCTL"; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        printf 'Cloudflare AOP update rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    printf 'Cloudflare AOP rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

_cloudflare_aop_required_by_proxy() {
    local domain="$1" vhost="$2" state_dir="${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}"
    local -a states=()
    [[ ! -L "$state_dir" ]] || return "$EX_USAGE"
    [[ -d "$state_dir" ]] || return 1
    shopt -s nullglob
    states=("${state_dir}"/*.listener)
    (( ${#states[@]} > 0 )) || return 1
    python3 - "$domain" "$vhost" "${states[@]}" <<'PY' >/dev/null 2>&1
import pathlib, re, sys
domain, vhost, *states = sys.argv[1:]
listeners = set()
for state in states:
    path = pathlib.Path(state)
    if not path.is_file() or path.is_symlink():
        raise SystemExit(64)
    listeners.add(path.read_text(encoding="ascii").strip().lower())
text = pathlib.Path(vhost).read_text(encoding="utf-8")
lines = text.splitlines(keepends=True)
start = None
depth = 0
for index, line in enumerate(lines):
    code = line.split("#", 1)[0]
    if start is None and re.match(r"^\s*server\s*\{", code):
        start, depth = index, 0
    if start is not None:
        depth += code.count("{") - code.count("}")
        if depth == 0:
            block = "".join(lines[start:index + 1])
            names = []
            for value in re.findall(r"(?m)^\s*server_name\s+([^;]+);", block):
                names.extend(value.split())
            if domain in names:
                endpoints = {
                    value.split()[0].lower()
                    for value in re.findall(r"(?m)^\s*listen\s+([^;]+);", block)
                }
                if listeners & endpoints:
                    raise SystemExit(0)
            start = None
raise SystemExit(1)
PY
}

cloudflare_aop_set() (
    local action="$1" domain="$2" ca_source="${3:-}" vhost ca_target temp='' ca_snapshot=''
    local backup_dir='' vhost_backup ca_backup=ABSENT mutation=0 committed=0
    validate_domain "$domain" || return "$EX_USAGE"
    vhost="${CLOUDFLARE_VHOST_DIR}/${domain}.conf"
    ca_target="${CLOUDFLARE_AOP_DIR}/${domain}.ca.pem"
    [[ -f "$vhost" && ! -L "$vhost" ]] || return "$EX_UNAVAILABLE"
    [[ ! -L "$CLOUDFLARE_AOP_DIR" && ! -L "$ca_target" ]] || return "$EX_USAGE"
    case "$action" in
        enable)
            validate_abs_path "AOP CA" "$ca_source"
            [[ ! -e "$ca_target" ]] || {
                printf 'Managed AOP CA already exists for %s; disable before replacing it.\n' "$domain" >&2
                return "$EX_USAGE"
            }
            ;;
        disable)
            [[ -f "$ca_target" && ! -L "$ca_target" ]] || return "$EX_UNAVAILABLE"
            if _cloudflare_aop_required_by_proxy "$domain" "$vhost"; then
                printf 'Disable proxy-only for %s before disabling its required AOP policy.\n' "$domain" >&2
                return "$EX_USAGE"
            else
                local dependency_rc=$?
                (( dependency_rc == 1 )) || return "$dependency_rc"
            fi
            ;;
        *) return "$EX_USAGE" ;;
    esac
    "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx || return "$EX_UNAVAILABLE"
    "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 || return 1
    temp=$(mktemp "${vhost}.cloudflare-aop.XXXXXX") || return 1
    if ! cp -p -- "$vhost" "$temp"; then
        rm -f -- "$temp"
        return 1
    fi
    _cloudflare_render_aop_vhost "$action" "$domain" "$ca_target" "$vhost" "$temp" || {
        local rc=$?
        rm -f -- "$temp"
        printf 'Unable to find exactly one managed HTTPS server for %s.\n' "$domain" >&2
        return "$rc"
    }
    install -d -m 0700 "$CLOUDFLARE_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CLOUDFLARE_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-cloudflare-aop-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    if [[ "$action" = enable ]]; then
        ca_snapshot="${backup_dir}/input-ca.pem"
        if ! snapshot_owned_file "AOP CA" "$ca_source" "$ca_snapshot" \
                || ! cloudflare_validate_aop_ca "$ca_snapshot"; then
            printf 'failed\n' > "${backup_dir}/status"
            rm -f -- "$temp"
            return "$EX_USAGE"
        fi
        ca_source="$ca_snapshot"
    fi
    vhost_backup="${backup_dir}/$(basename "$vhost")"
    if ! cp -p -- "$vhost" "$vhost_backup"; then
        printf 'failed\n' > "${backup_dir}/status"
        return 1
    fi
    if [[ -f "$ca_target" ]]; then
        ca_backup="${backup_dir}/$(basename "$ca_target")"
        if ! cp -p -- "$ca_target" "$ca_backup"; then
            printf 'failed\n' > "${backup_dir}/status"
            return 1
        fi
    fi
    if ! install -d -m 0750 "$CLOUDFLARE_AOP_DIR"; then
        printf 'failed\n' > "${backup_dir}/status"
        return 1
    fi
    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _cloudflare_aop_exit() {
        local exit_code=$?
        trap - EXIT INT TERM
        rm -f -- "$temp"
        if (( mutation != 0 && committed == 0 )); then
            _cloudflare_restore_aop "$vhost" "$vhost_backup" "$ca_target" "$ca_backup" \
                "$backup_dir" || exit_code=$EX_TEMPFAIL
        fi
        exit "$exit_code"
    }
    trap _cloudflare_aop_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mutation=1
    if [[ "$action" = enable ]]; then
        install -m 0644 "$ca_source" "$ca_target" || return 1
    fi
    mv -- "$temp" "$vhost" \
        && "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 \
        && nginx_reload_wait "$CLOUDFLARE_SYSTEMCTL" \
        || return "$EX_TEMPFAIL"
    if [[ "$action" = disable ]]; then rm -f -- "$ca_target" || return 1; fi
    printf 'completed\n' > "${backup_dir}/status"
    committed=1
    printf 'Cloudflare AOP %sd for %s.\nBackup: %s\n' "$action" "$domain" "$backup_dir"
)
_cloudflare_restore_orphan_aop() {
    local ca_target="$1" ca_backup="$2" backup_dir="$3"
    if cp -p -- "$ca_backup" "$ca_target" \
            && "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 \
            && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        printf 'Cloudflare orphan AOP cleanup rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    printf 'Cloudflare orphan AOP cleanup rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

cloudflare_aop_cleanup_orphan() (
    local domain="$1" vhost ca_target dump backup_dir ca_backup mutation=0 committed=0 rc state mode
    local state_dir="${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}"
    local -a states=()
    validate_domain "$domain" || return "$EX_USAGE"
    vhost="${CLOUDFLARE_VHOST_DIR}/${domain}.conf"
    ca_target="${CLOUDFLARE_AOP_DIR}/${domain}.ca.pem"
    [[ ! -L "$CLOUDFLARE_AOP_DIR" \
        && -f "$ca_target" && ! -L "$ca_target" ]] || return "$EX_UNAVAILABLE"
    if [[ -e "$vhost" || -L "$vhost" ]]; then
        [[ -f "$vhost" && ! -L "$vhost" ]] || return "$EX_USAGE"
        if grep -Fq 'LNMP CLOUDFLARE AOP' "$vhost"; then
            printf 'Managed AOP is still active for %s; use cloudflare aop disable.\n' \
                "$domain" >&2
            return "$EX_USAGE"
        fi
    fi
    if [[ -e "$state_dir" || -L "$state_dir" ]]; then
        [[ -d "$state_dir" && ! -L "$state_dir" && -O "$state_dir" ]] \
            || return "$EX_USAGE"
        if ! mode=$(stat -c '%a' "$state_dir" 2>/dev/null); then
            mode=$(stat -f '%Lp' "$state_dir" 2>/dev/null) || return "$EX_USAGE"
        fi
        [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return "$EX_USAGE"
        (( (8#$mode & 077) == 0 )) || return "$EX_USAGE"
        shopt -s nullglob
        states=("${state_dir}"/*.listener)
        for state in "${states[@]}"; do
            [[ -f "$state" && ! -L "$state" ]] || return "$EX_USAGE"
        done
        if [[ -f "$vhost" ]]; then
            if _cloudflare_aop_required_by_proxy "$domain" "$vhost"; then
                printf 'Disable proxy-only for %s before cleaning its AOP CA.\n' \
                    "$domain" >&2
                return "$EX_USAGE"
            else
                rc=$?
                (( rc == 1 )) || return "$rc"
            fi
        elif (( ${#states[@]} != 0 )); then
            printf 'Proxy-only listener state exists; restore the vhost or disable proxy-only first.\n' >&2
            return "$EX_USAGE"
        fi
    fi
    "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx || return "$EX_UNAVAILABLE"
    "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 || return 1
    dump=$(mktemp) || return 1
    timeout --signal=TERM --kill-after=5s 30s "$CLOUDFLARE_NGINX_BIN" -T \
        > "$dump" 2>&1 || {
        rm -f -- "$dump"
        return "$EX_TEMPFAIL"
    }
    if grep -Fq -- "$ca_target" "$dump"; then
        rm -f -- "$dump"
        printf 'Active Nginx configuration still references %s; refusing cleanup.\n' \
            "$ca_target" >&2
        return "$EX_USAGE"
    fi
    rm -f -- "$dump"
    install -d -m 0700 "$CLOUDFLARE_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CLOUDFLARE_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-cloudflare-aop-cleanup-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    ca_backup="${backup_dir}/$(basename "$ca_target")"
    cp -p -- "$ca_target" "$ca_backup" || return 1
    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _cloudflare_aop_cleanup_exit() {
        local exit_code=$?
        trap - EXIT INT TERM
        if (( mutation != 0 && committed == 0 )); then
            _cloudflare_restore_orphan_aop "$ca_target" "$ca_backup" "$backup_dir" \
                || exit_code=$EX_TEMPFAIL
        fi
        exit "$exit_code"
    }
    trap _cloudflare_aop_cleanup_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mutation=1
    rm -f -- "$ca_target" \
        && "$CLOUDFLARE_NGINX_BIN" -t >/dev/null 2>&1 \
        && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx \
        || return "$EX_TEMPFAIL"
    printf 'completed\n' > "${backup_dir}/status"
    committed=1
    printf 'Orphan Cloudflare AOP CA removed for %s.\nBackup: %s\n' "$domain" "$backup_dir"
)
CLOUDFLARE_EDGE_SYNC_BIN="${CLOUDFLARE_EDGE_SYNC_BIN:-/usr/local/bin/crowdsec-cloudflare-worker-bouncer}"
CLOUDFLARE_EDGE_SYNC_CONFIG="${CLOUDFLARE_EDGE_SYNC_CONFIG:-/etc/crowdsec/bouncers/crowdsec-cloudflare-worker-bouncer.yaml}"
CLOUDFLARE_EDGE_SYNC_SERVICE="${CLOUDFLARE_EDGE_SYNC_SERVICE:-/etc/systemd/system/crowdsec-cloudflare-worker-bouncer.service}"
CLOUDFLARE_EDGE_SYNC_STATE="${CLOUDFLARE_EDGE_SYNC_STATE:-/var/lib/crowdsec-cloudflare-worker-bouncer}"

cloudflare_edge_sync_cleanup() (
    local backup_dir='' mode remote_removed=0 committed=0
    local was_active=0 was_enabled=0 service_mutated=0 rollback_failed=0
    local unit=crowdsec-cloudflare-worker-bouncer
    [[ -f "$CLOUDFLARE_EDGE_SYNC_BIN" && ! -L "$CLOUDFLARE_EDGE_SYNC_BIN" \
        && -x "$CLOUDFLARE_EDGE_SYNC_BIN" && -O "$CLOUDFLARE_EDGE_SYNC_BIN" ]] \
        || {
        printf 'Legacy edge-sync binary is unavailable; remote cleanup cannot be proved.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    validate_private_file "legacy edge-sync config" "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        || return $?
    [[ ! -e "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" \
        && ! -L "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" ]] || {
        printf 'Remove the unsupported edge-sync .local overlay before cleanup.\n' >&2
        return "$EX_USAGE"
    }
    if ! mode=$(stat -c '%a' "$CLOUDFLARE_EDGE_SYNC_BIN" 2>/dev/null); then
        mode=$(stat -f '%Lp' "$CLOUDFLARE_EDGE_SYNC_BIN" 2>/dev/null) \
            || return "$EX_USAGE"
    fi
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 )) \
        || return "$EX_USAGE"
    if [[ -e "$CLOUDFLARE_EDGE_SYNC_SERVICE" || -L "$CLOUDFLARE_EDGE_SYNC_SERVICE" ]]; then
        [[ -f "$CLOUDFLARE_EDGE_SYNC_SERVICE" \
            && ! -L "$CLOUDFLARE_EDGE_SYNC_SERVICE" ]] || return "$EX_USAGE"
    fi
    if [[ -e "$CLOUDFLARE_EDGE_SYNC_STATE" || -L "$CLOUDFLARE_EDGE_SYNC_STATE" ]]; then
        [[ -d "$CLOUDFLARE_EDGE_SYNC_STATE" \
            && ! -L "$CLOUDFLARE_EDGE_SYNC_STATE" \
            && -O "$CLOUDFLARE_EDGE_SYNC_STATE" ]] || return "$EX_USAGE"
    fi
    install -d -m 0700 "$CLOUDFLARE_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CLOUDFLARE_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-edge-sync-retirement-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf '%s\n' "$CLOUDFLARE_EDGE_SYNC_BIN" "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        "$CLOUDFLARE_EDGE_SYNC_SERVICE" "$CLOUDFLARE_EDGE_SYNC_STATE" \
        > "${backup_dir}/managed-paths"
    chmod 0600 "${backup_dir}/managed-paths"
    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _cloudflare_edge_sync_cleanup_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        if (( committed == 0 )); then
            if (( remote_removed == 0 && service_mutated != 0 )); then
                if (( was_enabled != 0 )); then
                    "$CLOUDFLARE_SYSTEMCTL" enable "$unit" >/dev/null 2>&1 \
                        || rollback_failed=1
                fi
                if (( was_active != 0 )); then
                    "$CLOUDFLARE_SYSTEMCTL" start "$unit" >/dev/null 2>&1 \
                        && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet "$unit" \
                        || rollback_failed=1
                fi
                if (( rollback_failed == 0 )); then
                    printf 'remote-cleanup-unknown-rolled-back\n' > "${backup_dir}/status"
                else
                    printf 'rollback-failed\n' > "${backup_dir}/status"
                    exit_code=$EX_TEMPFAIL
                fi
            elif (( remote_removed != 0 )); then
                printf 'local-cleanup-failed\n' > "${backup_dir}/status"
            else
                printf 'failed\n' > "${backup_dir}/status"
            fi
            chmod 0600 "${backup_dir}/status"
            printf 'Legacy edge-sync cleanup incomplete; local recovery files retained where possible. Backup: %s\n' \
                "$backup_dir" >&2
        fi
        exit "$exit_code"
    }
    trap _cloudflare_edge_sync_cleanup_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if "$CLOUDFLARE_SYSTEMCTL" is-active --quiet "$unit"; then was_active=1; fi
    if "$CLOUDFLARE_SYSTEMCTL" is-enabled --quiet "$unit"; then was_enabled=1; fi
    service_mutated=1
    if (( was_active != 0 )); then
        "$CLOUDFLARE_SYSTEMCTL" stop "$unit" || return "$EX_TEMPFAIL"
        "$CLOUDFLARE_SYSTEMCTL" is-active --quiet "$unit" \
            && return "$EX_TEMPFAIL"
    fi
    if (( was_enabled != 0 )); then
        "$CLOUDFLARE_SYSTEMCTL" disable "$unit" >/dev/null 2>&1 \
            || return "$EX_TEMPFAIL"
    fi
    timeout --signal=TERM --kill-after=5s 90s "$CLOUDFLARE_EDGE_SYNC_BIN" \
        -d -c "$CLOUDFLARE_EDGE_SYNC_CONFIG" </dev/null \
        >/dev/null 2>&1 || return "$EX_TEMPFAIL"
    remote_removed=1
    printf 'remote-removed\n' > "${backup_dir}/status"
    rm -f -- "$CLOUDFLARE_EDGE_SYNC_BIN" "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        "$CLOUDFLARE_EDGE_SYNC_SERVICE" || return 1
    rm -rf -- "$CLOUDFLARE_EDGE_SYNC_STATE" || return 1
    "$CLOUDFLARE_SYSTEMCTL" daemon-reload || return "$EX_TEMPFAIL"
    remove_installed_version CROWDSEC_CLOUDFLARE_WORKER || return 1
    printf 'completed\n' > "${backup_dir}/status"
    committed=1
    printf 'Legacy Cloudflare edge-sync deployment removed.\nBackup: %s\n' "$backup_dir"
)



CLOUDFLARE_PROXY_STATE_DIR="${CLOUDFLARE_PROXY_STATE_DIR:-/var/lib/lnmp/cloudflare-proxy}"
CLOUDFLARE_PROXY_RULES_FILE="${CLOUDFLARE_PROXY_RULES_FILE:-/etc/lnmp/cloudflare-proxy.nft}"
CLOUDFLARE_PROXY_SERVICE="${CLOUDFLARE_PROXY_SERVICE:-/etc/systemd/system/lnmp-cloudflare-proxy.service}"
CLOUDFLARE_PROXY_LIVE_SNAPSHOT="${CLOUDFLARE_PROXY_LIVE_SNAPSHOT:-${CLOUDFLARE_PROXY_STATE_DIR}/live.rules}"
CLOUDFLARE_NFT_BIN="${CLOUDFLARE_NFT_BIN:-nft}"

cloudflare_proxy_validate_listener() {
    local listen="$1"
    python3 - "$listen" <<'PY' >/dev/null 2>&1 || {
import ipaddress, re, sys
value = sys.argv[1]
match = re.fullmatch(r"(?:\[([0-9A-Fa-f:]+)\]|((?:[0-9]{1,3}\.){3}[0-9]{1,3})):(\d+)", value)
if not match:
    raise SystemExit(1)
address = ipaddress.ip_address(match.group(1) or match.group(2))
port = int(match.group(3))
if port != 443 or address.is_unspecified or address.is_loopback or address.is_multicast:
    raise SystemExit(1)
PY
        printf 'Proxy-only listener must be an explicit non-loopback IP on port 443.\n' >&2
        return "$EX_USAGE"
    }
}

cloudflare_proxy_validate_vhosts() {
    local listen="$1" dump rc=0
    dump=$(mktemp) || return 1
    timeout --signal=TERM --kill-after=5s 30s "$CLOUDFLARE_NGINX_BIN" -T \
        > "$dump" 2>&1 || {
        rm -f -- "$dump"
        printf 'Unable to inspect the complete active Nginx configuration.\n' >&2
        return "$EX_TEMPFAIL"
    }
    python3 - "$listen" "$CLOUDFLARE_AOP_DIR" "$dump" <<'PY' >/dev/null 2>&1 || rc=$?
import ipaddress, pathlib, re, sys
listen, aop_root, dump = sys.argv[1:]
selected = listen.lower()
aop_root = pathlib.Path(aop_root).resolve()
text = pathlib.Path(dump).read_text(encoding="utf-8")
lines = text.splitlines(keepends=True)
start = None
depth = 0
blocks = []
for index, line in enumerate(lines):
    code = line.split("#", 1)[0]
    if start is None and re.match(r"^\s*server\s*\{", code):
        start, depth = index, 0
    if start is not None:
        depth += code.count("{") - code.count("}")
        if depth == 0:
            blocks.append("".join(lines[start:index + 1]))
            start = None
exact = 0
for block in blocks:
    names = []
    for value in re.findall(r"(?m)^\s*server_name\s+([^;]+);", block):
        names.extend(value.split())
    for directive in re.findall(r"(?m)^\s*listen\s+([^;]+);", block):
        endpoint = directive.split()[0].lower()
        if not (re.search(r"(?:^|:)443$", endpoint) or endpoint.endswith("]:443")):
            continue
        if endpoint in ("443", "*:443", "0.0.0.0:443", "[::]:443"):
            if not re.search(r"(?m)^\s*ssl_reject_handshake\s+on\s*;", block):
                raise SystemExit(1)
            continue
        if endpoint.startswith("[") and "]:" in endpoint:
            host = endpoint[1:].rsplit("]:", 1)[0]
        elif ":" in endpoint:
            host = endpoint.rsplit(":", 1)[0]
        else:
            raise SystemExit(1)
        try:
            ipaddress.ip_address(host)
        except ValueError:
            raise SystemExit(1)
        if endpoint != selected:
            continue
        exact += 1
        marker = re.compile(
            r"(?m)^\s*# BEGIN LNMP CLOUDFLARE AOP\s*\n"
            r"\s*ssl_client_certificate\s+([^;\n]+);\s*\n"
            r"\s*ssl_verify_client\s+on\s*;\s*\n"
            r"\s*# END LNMP CLOUDFLARE AOP\s*$"
        )
        matches = marker.findall(block)
        if len(matches) != 1:
            raise SystemExit(1)
        ca_path = pathlib.Path(matches[0])
        if not ca_path.is_file() or ca_path.is_symlink() or ca_path.resolve().parent != aop_root:
            raise SystemExit(1)
        suffix = ".ca.pem"
        if not ca_path.name.endswith(suffix) or ca_path.name[:-len(suffix)] not in names:
            raise SystemExit(1)
if exact == 0:
    raise SystemExit(1)
PY
    rm -f -- "$dump"
    if (( rc != 0 )); then
        printf 'Proxy-only requires dedicated-IP HTTPS vhosts with complete managed AOP; shared active listeners are refused.\n' >&2
        return "$EX_USAGE"
    fi
}

_cloudflare_proxy_state_id() {
    printf '%s' "$1" | sha256sum | cut -c1-16
}

_cloudflare_proxy_render() {
    local output="$1" table_exists="$2"
    shift 2
    python3 - "$CLOUDFLARE_REAL_IP_FILE" "$output" "$table_exists" "$@" <<'PY'
import ipaddress, pathlib, re, sys
real_ip_file, output, table_exists, *state_files = sys.argv[1:]
ranges = []
for line in pathlib.Path(real_ip_file).read_text(encoding="utf-8").splitlines():
    match = re.fullmatch(r"set_real_ip_from\s+([^;]+);", line)
    if match:
        ranges.append(ipaddress.ip_network(match.group(1), strict=True))
v4 = [value for value in ranges if value.version == 4]
v6 = [value for value in ranges if value.version == 6]
if len(v4) < 15 or len(v6) < 7 or len(ranges) != len(set(ranges)):
    raise SystemExit(75)
if any(not value.is_global for value in ranges):
    raise SystemExit(75)
if len(list(ipaddress.collapse_addresses(v4))) != len(v4):
    raise SystemExit(75)
if len(list(ipaddress.collapse_addresses(v6))) != len(v6):
    raise SystemExit(75)
listeners = [pathlib.Path(path).read_text(encoding="ascii").strip() for path in state_files]
if len(listeners) != len(set(listeners)):
    raise SystemExit(64)
lines = []
if table_exists == "1":
    lines.append("delete table inet lnmp_cloudflare_proxy")
elif table_exists == "replace":
    lines.append("destroy table inet lnmp_cloudflare_proxy")
lines.extend([
    "table inet lnmp_cloudflare_proxy {",
    "  set cloudflare_v4 { type ipv4_addr; flags interval; elements = { " + ", ".join(map(str, v4)) + " } }",
    "  set cloudflare_v6 { type ipv6_addr; flags interval; elements = { " + ", ".join(map(str, v6)) + " } }",
    "  chain input {",
    "    type filter hook input priority -20; policy accept;",
])
for value in listeners:
    if value.startswith("["):
        host, port = value[1:].rsplit("]:", 1)
        address = ipaddress.ip_address(host)
        if address.version != 6 or port != "443":
            raise SystemExit(64)
        lines.append(f"    ip6 daddr {address} tcp dport 443 ip6 saddr @cloudflare_v6 accept")
        lines.append(f"    ip6 daddr {address} tcp dport 443 drop")
    else:
        host, port = value.rsplit(":", 1)
        address = ipaddress.ip_address(host)
        if address.version != 4 or port != "443":
            raise SystemExit(64)
        lines.append(f"    ip daddr {address} tcp dport 443 ip saddr @cloudflare_v4 accept")
        lines.append(f"    ip daddr {address} tcp dport 443 drop")
lines.extend(["  }", "}"])
pathlib.Path(output).write_text("\n".join(lines) + "\n", encoding="ascii")
PY
}

_cloudflare_proxy_apply() {
    local table_exists=0 script rc=0 snapshot_temp=''
    local -a listeners=("$@")
    command -v "$CLOUDFLARE_NFT_BIN" >/dev/null 2>&1 || return "$EX_UNAVAILABLE"
    "$CLOUDFLARE_NFT_BIN" list table inet lnmp_cloudflare_proxy >/dev/null 2>&1 \
        && table_exists=1
    if (( ${#listeners[@]} == 0 )); then
        if (( table_exists != 0 )); then
            "$CLOUDFLARE_NFT_BIN" delete table inet lnmp_cloudflare_proxy || return $?
        fi
        rm -f -- "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT"
        return $?
    fi
    script=$(mktemp) || return 1
    _cloudflare_proxy_render "$script" "$table_exists" "${listeners[@]}" || rc=$?
    if (( rc == 0 )); then
        "$CLOUDFLARE_NFT_BIN" -f "$script" || rc=$?
    fi
    rm -f -- "$script"
    (( rc == 0 )) || return "$EX_TEMPFAIL"
    [[ ! -L "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || return "$EX_USAGE"
    snapshot_temp=$(mktemp "${CLOUDFLARE_PROXY_STATE_DIR}/.live-rules.XXXXXX") || return 1
    if ! "$CLOUDFLARE_NFT_BIN" list table inet lnmp_cloudflare_proxy > "$snapshot_temp"; then
        rm -f -- "$snapshot_temp"
        return "$EX_TEMPFAIL"
    fi
    chmod 0600 "$snapshot_temp"
    mv -- "$snapshot_temp" "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" || {
        rm -f -- "$snapshot_temp"
        return "$EX_TEMPFAIL"
    }
}

_cloudflare_proxy_persist() {
    local rules_temp='' service_temp='' nft_path rc=0
    local -a listeners=("$@")
    if (( ${#listeners[@]} == 0 )); then
        "$CLOUDFLARE_SYSTEMCTL" disable --now lnmp-cloudflare-proxy >/dev/null 2>&1 || true
        rm -f -- "$CLOUDFLARE_PROXY_RULES_FILE" "$CLOUDFLARE_PROXY_SERVICE"
        "$CLOUDFLARE_SYSTEMCTL" daemon-reload
        return $?
    fi
    [[ ! -L "$CLOUDFLARE_PROXY_RULES_FILE" && ! -L "$CLOUDFLARE_PROXY_SERVICE" ]] \
        || return "$EX_USAGE"
    nft_path=$(command -v "$CLOUDFLARE_NFT_BIN") || return "$EX_UNAVAILABLE"
    install -d -m 0700 "$(dirname "$CLOUDFLARE_PROXY_RULES_FILE")" || return 1
    install -d -m 0755 "$(dirname "$CLOUDFLARE_PROXY_SERVICE")" || return 1
    rules_temp=$(mktemp "$(dirname "$CLOUDFLARE_PROXY_RULES_FILE")/.cloudflare-proxy.XXXXXX") \
        || return 1
    service_temp=$(mktemp "$(dirname "$CLOUDFLARE_PROXY_SERVICE")/.cloudflare-proxy-service.XXXXXX") \
        || { rm -f -- "$rules_temp"; return 1; }
    _cloudflare_proxy_render "$rules_temp" replace "${listeners[@]}" || rc=$?
    if (( rc == 0 )); then
        sed -e "s|{{NFT}}|${nft_path}|g" \
            -e "s|{{RULES}}|${CLOUDFLARE_PROXY_RULES_FILE}|g" \
            "${cur_dir}/conf/cloudflare/lnmp-cloudflare-proxy.service" > "$service_temp" \
            || rc=$?
    fi
    if (( rc == 0 )); then
        chmod 0600 "$rules_temp"
        chmod 0644 "$service_temp"
        mv -- "$rules_temp" "$CLOUDFLARE_PROXY_RULES_FILE" || rc=$?
    fi
    if (( rc == 0 )); then
        mv -- "$service_temp" "$CLOUDFLARE_PROXY_SERVICE" || rc=$?
    fi
    rm -f -- "$rules_temp" "$service_temp"
    if (( rc == 0 )); then
        "$CLOUDFLARE_SYSTEMCTL" daemon-reload \
            && "$CLOUDFLARE_SYSTEMCTL" enable --now lnmp-cloudflare-proxy \
            || rc=$?
    fi
    (( rc == 0 )) || return "$EX_TEMPFAIL"
}

cloudflare_proxy_enable() (
    local listen="$1" id pending final applied=0 persisted=0 committed=0
    local -a existing=()
    cloudflare_proxy_validate_listener "$listen" || return $?
    cloudflare_proxy_validate_vhosts "$listen" || return $?
    [[ -f "$CLOUDFLARE_REAL_IP_FILE" && ! -L "$CLOUDFLARE_REAL_IP_FILE" ]] \
        || return "$EX_UNAVAILABLE"
    [[ ! -L "$CLOUDFLARE_PROXY_STATE_DIR" ]] || return "$EX_USAGE"
    install -d -m 0700 "$CLOUDFLARE_PROXY_STATE_DIR" || return 1
    id=$(_cloudflare_proxy_state_id "$listen")
    final="${CLOUDFLARE_PROXY_STATE_DIR}/${id}.listener"
    [[ ! -e "$final" ]] || return "$EX_USAGE"
    pending=$(mktemp "${CLOUDFLARE_PROXY_STATE_DIR}/.${id}.pending.XXXXXX") || return 1
    printf '%s\n' "$listen" > "$pending"
    chmod 0600 "$pending"
    shopt -s nullglob
    existing=("${CLOUDFLARE_PROXY_STATE_DIR}"/*.listener)
    if (( ${#existing[@]} == 0 )); then
        [[ ! -e "$CLOUDFLARE_PROXY_RULES_FILE" && ! -L "$CLOUDFLARE_PROXY_RULES_FILE" \
            && ! -e "$CLOUDFLARE_PROXY_SERVICE" && ! -L "$CLOUDFLARE_PROXY_SERVICE" \
            && ! -e "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" \
            && ! -L "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || {
            rm -f -- "$pending"
            return "$EX_USAGE"
        }
        if "$CLOUDFLARE_NFT_BIN" list table inet lnmp_cloudflare_proxy >/dev/null 2>&1; then
            printf 'Refusing to replace an unmanaged lnmp_cloudflare_proxy nftables table.\n' >&2
            rm -f -- "$pending"
            return "$EX_USAGE"
        fi
    else
        [[ -f "$CLOUDFLARE_PROXY_RULES_FILE" && ! -L "$CLOUDFLARE_PROXY_RULES_FILE" \
            && -f "$CLOUDFLARE_PROXY_SERVICE" && ! -L "$CLOUDFLARE_PROXY_SERVICE" \
            && -f "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" \
            && ! -L "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || {
            rm -f -- "$pending"
            return "$EX_UNAVAILABLE"
        }
    fi
    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _cloudflare_proxy_enable_exit() {
        local exit_code=$?
        trap - EXIT INT TERM
        if (( committed == 0 )); then
            if (( applied != 0 )); then
                _cloudflare_proxy_apply "${existing[@]}" >/dev/null 2>&1 \
                    || exit_code=$EX_TEMPFAIL
            fi
            if (( persisted != 0 )); then
                _cloudflare_proxy_persist "${existing[@]}" >/dev/null 2>&1 \
                    || exit_code=$EX_TEMPFAIL
            fi
        fi
        rm -f -- "$pending"
        exit "$exit_code"
    }
    trap _cloudflare_proxy_enable_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    applied=1
    _cloudflare_proxy_apply "${existing[@]}" "$pending" || return $?
    persisted=1
    _cloudflare_proxy_persist "${existing[@]}" "$pending" || return $?
    trap '' INT TERM
    mv -- "$pending" "$final" || return 1
    committed=1
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf 'Cloudflare proxy-only enabled for %s.\n' "$listen"
)

cloudflare_proxy_disable() (
    local listen="$1" id final saved applied=0 persisted=0 committed=0
    local -a remaining=()
    cloudflare_proxy_validate_listener "$listen" || return $?
    id=$(_cloudflare_proxy_state_id "$listen")
    final="${CLOUDFLARE_PROXY_STATE_DIR}/${id}.listener"
    [[ -f "$final" && ! -L "$final" ]] || return "$EX_UNAVAILABLE"
    [[ -f "$CLOUDFLARE_PROXY_RULES_FILE" && ! -L "$CLOUDFLARE_PROXY_RULES_FILE" \
        && -f "$CLOUDFLARE_PROXY_SERVICE" && ! -L "$CLOUDFLARE_PROXY_SERVICE" \
        && -f "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" \
        && ! -L "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || return "$EX_UNAVAILABLE"
    saved=$(mktemp) || return 1
    cp -p -- "$final" "$saved" || { rm -f -- "$saved"; return 1; }
    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _cloudflare_proxy_disable_exit() {
        local exit_code=$?
        trap - EXIT INT TERM
        if (( committed == 0 )); then
            cp -p -- "$saved" "$final" >/dev/null 2>&1 || exit_code=$EX_TEMPFAIL
            if (( applied != 0 )); then
                _cloudflare_proxy_apply "${remaining[@]}" "$final" >/dev/null 2>&1 \
                    || exit_code=$EX_TEMPFAIL
            fi
            if (( persisted != 0 )); then
                _cloudflare_proxy_persist "${remaining[@]}" "$final" >/dev/null 2>&1 \
                    || exit_code=$EX_TEMPFAIL
            fi
        fi
        rm -f -- "$saved"
        exit "$exit_code"
    }
    trap _cloudflare_proxy_disable_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    rm -f -- "$final"
    shopt -s nullglob
    remaining=("${CLOUDFLARE_PROXY_STATE_DIR}"/*.listener)
    applied=1
    _cloudflare_proxy_apply "${remaining[@]}" || return $?
    persisted=1
    _cloudflare_proxy_persist "${remaining[@]}" || return $?
    committed=1
    printf 'Cloudflare proxy-only disabled for %s.\n' "$listen"
)

cloudflare_proxy_inspect() {
    local state listener expected live rc=0
    local -a states=()
    shopt -s nullglob
    states=("${CLOUDFLARE_PROXY_STATE_DIR}"/*.listener)
    (( ${#states[@]} > 0 )) || return "$EX_UNAVAILABLE"
    [[ -f "$CLOUDFLARE_PROXY_RULES_FILE" && ! -L "$CLOUDFLARE_PROXY_RULES_FILE" \
        && -f "$CLOUDFLARE_PROXY_SERVICE" && ! -L "$CLOUDFLARE_PROXY_SERVICE" \
        && -f "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" \
        && ! -L "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" ]] || return "$EX_UNAVAILABLE"
    for state in "${states[@]}"; do
        [[ -f "$state" && ! -L "$state" ]] || return "$EX_USAGE"
        IFS= read -r listener < "$state"
        cloudflare_proxy_validate_listener "$listener" || return $?
        cloudflare_proxy_validate_vhosts "$listener" || return $?
    done
    "$CLOUDFLARE_SYSTEMCTL" is-enabled --quiet lnmp-cloudflare-proxy \
        && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet lnmp-cloudflare-proxy \
        || return "$EX_UNAVAILABLE"
    expected=$(mktemp) || return 1
    live=$(mktemp) || { rm -f -- "$expected"; return 1; }
    _cloudflare_proxy_render "$expected" replace "${states[@]}" || rc=$?
    if (( rc == 0 )); then
        cmp -s -- "$expected" "$CLOUDFLARE_PROXY_RULES_FILE" || rc=1
    fi
    if (( rc == 0 )); then
        "$CLOUDFLARE_NFT_BIN" list table inet lnmp_cloudflare_proxy > "$live" 2>/dev/null \
            || rc=$?
    fi
    if (( rc == 0 )); then
        cmp -s -- "$live" "$CLOUDFLARE_PROXY_LIVE_SNAPSHOT" || rc=1
    fi
    rm -f -- "$expected" "$live"
    (( rc == 0 )) || return "$EX_TEMPFAIL"
}
