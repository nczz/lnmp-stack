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
    command -v "$CLOUDFLARE_CURL_BIN" >/dev/null 2>&1 || {
        printf 'curl is required for Cloudflare CIDR updates.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    timeout --signal=TERM --kill-after=5s 30s \
        "$CLOUDFLARE_CURL_BIN" -q --proto '=https' --tlsv1.2 \
        --fail --silent --show-error --location --max-redirs 2 \
        --connect-timeout 5 --max-time 20 --output "$output" "$url" </dev/null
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
        while IFS= read -r cidr; do
            [[ -z "$cidr" ]] || printf 'set_real_ip_from %s;\n' "$cidr"
        done < "$ipv4_file"
        while IFS= read -r cidr; do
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
            && "$systemctl_bin" reload nginx \
            && "$systemctl_bin" is-active --quiet nginx; then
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
    if [[ -f "$target" ]] && cmp -s -- "$target" "$rendered"; then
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
        && "$CLOUDFLARE_SYSTEMCTL" reload nginx \
        && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx \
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
            && "$CLOUDFLARE_SYSTEMCTL" reload nginx \
            && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx; then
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
    local action="$1" domain="$2" ca_source="${3:-}" vhost ca_target temp=''
    local backup_dir='' vhost_backup ca_backup=ABSENT mutation=0 committed=0
    validate_domain "$domain" || return "$EX_USAGE"
    vhost="${CLOUDFLARE_VHOST_DIR}/${domain}.conf"
    ca_target="${CLOUDFLARE_AOP_DIR}/${domain}.ca.pem"
    [[ -f "$vhost" && ! -L "$vhost" ]] || return "$EX_UNAVAILABLE"
    [[ ! -L "$CLOUDFLARE_AOP_DIR" && ! -L "$ca_target" ]] || return "$EX_USAGE"
    case "$action" in
        enable)
            validate_abs_path "AOP CA" "$ca_source"
            cloudflare_validate_aop_ca "$ca_source" || return $?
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
        && "$CLOUDFLARE_SYSTEMCTL" reload nginx \
        && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet nginx \
        || return "$EX_TEMPFAIL"
    if [[ "$action" = disable ]]; then rm -f -- "$ca_target" || return 1; fi
    printf 'completed\n' > "${backup_dir}/status"
    committed=1
    printf 'Cloudflare AOP %sd for %s.\nBackup: %s\n' "$action" "$domain" "$backup_dir"
)

CLOUDFLARE_EDGE_SYNC_BIN="${CLOUDFLARE_EDGE_SYNC_BIN:-/usr/local/bin/crowdsec-cloudflare-worker-bouncer}"
CLOUDFLARE_EDGE_SYNC_CONFIG="${CLOUDFLARE_EDGE_SYNC_CONFIG:-/etc/crowdsec/bouncers/crowdsec-cloudflare-worker-bouncer.yaml}"
CLOUDFLARE_EDGE_SYNC_SERVICE="${CLOUDFLARE_EDGE_SYNC_SERVICE:-/etc/systemd/system/crowdsec-cloudflare-worker-bouncer.service}"
CLOUDFLARE_EDGE_SYNC_STATE="${CLOUDFLARE_EDGE_SYNC_STATE:-/var/lib/crowdsec-cloudflare-worker-bouncer}"

cloudflare_edge_sync_validate_config() {
    local source="$1"
    validate_private_file "Cloudflare Worker bouncer config" "$source" || return $?
    python3 - "$source" <<'PY' >/dev/null 2>&1 || {
import collections, ipaddress, pathlib, re, sys, urllib.parse

text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
if "$" in text or "\t" in text:
    raise SystemExit(1)

def scalar(raw):
    value = raw.strip()
    if not value or value.startswith("#"):
        return ""
    if value[0] in ("'", '"'):
        quote = value[0]
        end = value.find(quote, 1)
        if end < 0 or value[end + 1:].strip().lstrip("#"):
            raise ValueError("unsupported quoted scalar")
        return value[1:end]
    return value.split(" #", 1)[0].strip()

expected_sensitive = {
    "lapi_key": ("crowdsec_config", "lapi_key"),
    "lapi_url": ("crowdsec_config", "lapi_url"),
    "insecure_skip_verify": ("crowdsec_config", "insecure_skip_verify"),
    "log_level": ("log_level",),
    "log_mode": ("log_mode",),
}
paths = set()
values = {}
counts = collections.Counter()
stack = []
for raw in text.splitlines():
    if not raw.strip() or raw.lstrip().startswith("#"):
        continue
    indent = len(raw) - len(raw.lstrip(" "))
    content = raw.lstrip(" ")
    if content.startswith("- "):
        content = content[2:].lstrip()
    match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_-]*):(?:\s*(.*))?", content)
    if not match:
        continue
    key, raw_value = match.group(1), match.group(2) or ""
    while stack and indent <= stack[-1][0]:
        stack.pop()
    path = tuple(item[1] for item in stack) + (key,)
    paths.add(path)
    counts[path] += 1
    if key in expected_sensitive:
        if path != expected_sensitive[key] or counts[path] != 1:
            raise SystemExit(1)
    value = scalar(raw_value)
    if value:
        values[path] = value
    else:
        stack.append((indent, key))

required_containers = {
    ("crowdsec_config",),
    ("cloudflare_config",),
    ("cloudflare_config", "accounts"),
}
required_values = {
    ("crowdsec_config", "lapi_key"),
    ("crowdsec_config", "lapi_url"),
    ("cloudflare_config", "accounts", "id"),
    ("cloudflare_config", "accounts", "zones", "zone_id"),
    ("cloudflare_config", "accounts", "token"),
}
valid = required_containers <= paths
valid = valid and all(values.get(path) for path in required_values)
valid = valid and counts[("crowdsec_config",)] == 1
valid = valid and counts[("cloudflare_config",)] == 1
valid = valid and counts[("cloudflare_config", "accounts")] == 1
skip_verify = values.get(("crowdsec_config", "insecure_skip_verify"), "false")
valid = valid and skip_verify.lower() != "true"
level = values.get(("log_level",), "info").lower()
mode = values.get(("log_mode",), "stdout").lower()
valid = valid and level in ("trace", "debug", "info") and mode == "stdout"
url = urllib.parse.urlsplit(values.get(("crowdsec_config", "lapi_url"), ""))
valid = valid and url.scheme in ("http", "https") and bool(url.hostname)
valid = valid and not url.username and not url.password and not url.query and not url.fragment
if url.scheme == "http":
    try:
        address = ipaddress.ip_address(url.hostname or "")
        valid = valid and (address.is_private or address.is_loopback)
    except ValueError:
        valid = False
raise SystemExit(0 if valid else 1)
PY
        printf 'Cloudflare Worker bouncer config is incomplete, unsafe, or uses incompatible logging.\n' >&2
        return "$EX_USAGE"
    }
}

_cloudflare_edge_sync_remove() {
    timeout --signal=TERM --kill-after=5s 30s \
        "$CLOUDFLARE_SYSTEMCTL" stop crowdsec-cloudflare-worker-bouncer \
        >/dev/null 2>&1 || true
    "$CLOUDFLARE_SYSTEMCTL" disable crowdsec-cloudflare-worker-bouncer >/dev/null 2>&1 || true
    rm -f -- "$CLOUDFLARE_EDGE_SYNC_BIN" "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        "$CLOUDFLARE_EDGE_SYNC_SERVICE"
    rm -rf -- "$CLOUDFLARE_EDGE_SYNC_STATE"
    "$CLOUDFLARE_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
}

_cloudflare_edge_sync_remote_cleanup() {
    timeout --signal=TERM --kill-after=5s 30s \
        "$CLOUDFLARE_SYSTEMCTL" stop crowdsec-cloudflare-worker-bouncer \
        >/dev/null 2>&1 || true
    timeout --signal=TERM --kill-after=5s 90s "$CLOUDFLARE_EDGE_SYNC_BIN" \
        -d -c "$CLOUDFLARE_EDGE_SYNC_CONFIG" </dev/null >/dev/null 2>&1
}

_cloudflare_edge_sync_record_cleanup_failure() {
    local backup_dir
    install -d -m 0700 "$CLOUDFLARE_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CLOUDFLARE_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-cloudflare-edge-cleanup-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    cp -p -- "$CLOUDFLARE_EDGE_SYNC_CONFIG" "${backup_dir}/worker.yaml" || return 1
    printf '%s\n' \
        "$CLOUDFLARE_EDGE_SYNC_BIN" \
        "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        "$CLOUDFLARE_EDGE_SYNC_SERVICE" > "${backup_dir}/managed-paths"
    printf 'remote-cleanup-failed\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/worker.yaml" "${backup_dir}/managed-paths" \
        "${backup_dir}/status"
    printf 'Cloudflare remote cleanup failed; local recovery files retained. Backup: %s\n' \
        "$backup_dir" >&2
}

CLOUDFLARE_JOURNALCTL_BIN="${CLOUDFLARE_JOURNALCTL_BIN:-journalctl}"

_cloudflare_edge_sync_wait_ready() {
    local invocation_id="$1" attempt logs current_invocation
    command -v "$CLOUDFLARE_JOURNALCTL_BIN" >/dev/null 2>&1 || return "$EX_UNAVAILABLE"
    [[ "$invocation_id" =~ ^[0-9a-fA-F]{32}$ ]] || return "$EX_TEMPFAIL"
    for (( attempt = 0; attempt < 30; attempt++ )); do
        "$CLOUDFLARE_SYSTEMCTL" is-active --quiet crowdsec-cloudflare-worker-bouncer \
            || return "$EX_TEMPFAIL"
        logs=$("$CLOUDFLARE_JOURNALCTL_BIN" \
            "_SYSTEMD_INVOCATION_ID=${invocation_id}" --no-pager --output cat 2>/dev/null) \
            || return "$EX_TEMPFAIL"
        if grep -Fq 'Successfully deployed infra for all accounts' <<< "$logs"; then
            current_invocation=$("$CLOUDFLARE_SYSTEMCTL" show --property InvocationID \
                --value crowdsec-cloudflare-worker-bouncer) || return "$EX_TEMPFAIL"
            [[ "$current_invocation" = "$invocation_id" ]] \
                && "$CLOUDFLARE_SYSTEMCTL" is-active --quiet crowdsec-cloudflare-worker-bouncer \
                && return 0
            return "$EX_TEMPFAIL"
        fi
        sleep 2
    done
    printf 'Cloudflare Worker bouncer did not finish initialization within 60 seconds.\n' >&2
    return "$EX_TEMPFAIL"
}

cloudflare_edge_sync_install() (
    local config_source="$1" arch url sha archive='' temp='' release_dir committed=0 mutation=0
    local config_dir service_temp='' invocation_id remote_mutation=0 cleanup_ok=1
    cloudflare_edge_sync_validate_config "$config_source" || return $?
    [[ -f "$CLOUDFLARE_REAL_IP_FILE" && ! -L "$CLOUDFLARE_REAL_IP_FILE" ]] || {
        printf 'Install Cloudflare real-IP reconciliation before edge sync.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    for path in "$CLOUDFLARE_EDGE_SYNC_BIN" "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
            "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" "$CLOUDFLARE_EDGE_SYNC_SERVICE" \
            "$CLOUDFLARE_EDGE_SYNC_STATE"; do
        [[ ! -e "$path" && ! -L "$path" ]] || {
            printf 'Cloudflare edge-sync managed target already exists: %s\n' "$path" >&2
            return "$EX_USAGE"
        }
    done
    read_installed_version CROWDSEC_CLOUDFLARE_WORKER >/dev/null 2>&1 && {
        printf 'Cloudflare edge-sync version state already exists; refusing unmanaged adoption.\n' >&2
        return "$EX_USAGE"
    }
    arch=$(uname -m)
    case "$arch" in
        x86_64) url="$CROWDSEC_CLOUDFLARE_WORKER_AMD64_URL"; sha="$CROWDSEC_CLOUDFLARE_WORKER_AMD64_SHA256" ;;
        aarch64|arm64) url="$CROWDSEC_CLOUDFLARE_WORKER_ARM64_URL"; sha="$CROWDSEC_CLOUDFLARE_WORKER_ARM64_SHA256" ;;
        *) printf 'Unsupported Cloudflare Worker bouncer architecture: %s\n' "$arch" >&2; return "$EX_UNAVAILABLE" ;;
    esac
    archive="${cur_dir}/src/$(basename "$url")"
    # shellcheck disable=SC2329  # Invoked indirectly by the EXIT trap.
    _cloudflare_edge_sync_exit() {
        local rc=$?
        trap - EXIT INT TERM
        [[ -z "$temp" ]] || rm -rf -- "$temp"
        rm -f -- "$archive" "${archive}.part" "${service_temp:-}"
        if (( mutation != 0 && committed == 0 )); then
            if (( remote_mutation != 0 )); then
                _cloudflare_edge_sync_remote_cleanup || cleanup_ok=0
            fi
            if (( cleanup_ok != 0 )); then
                _cloudflare_edge_sync_remove
                remove_installed_version CROWDSEC_CLOUDFLARE_WORKER >/dev/null 2>&1 || true
            else
                "$CLOUDFLARE_SYSTEMCTL" disable crowdsec-cloudflare-worker-bouncer \
                    >/dev/null 2>&1 || true
                _cloudflare_edge_sync_record_cleanup_failure || true
                rc=$EX_TEMPFAIL
            fi
        fi
        exit "$rc"
    }
    trap _cloudflare_edge_sync_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    download_src "CrowdSec Cloudflare Worker bouncer ${CROWDSEC_CLOUDFLARE_WORKER_VER}" \
        "$url" "$sha" || return $?
    temp=$(mktemp -d) || return 1
    tar -xzf "$archive" -C "$temp" || return 1
    release_dir="${temp}/crowdsec-cloudflare-worker-bouncer-v${CROWDSEC_CLOUDFLARE_WORKER_VER}"
    [[ -x "${release_dir}/crowdsec-cloudflare-worker-bouncer" ]] || return "$EX_UNAVAILABLE"
    mutation=1
    config_dir=$(dirname "$CLOUDFLARE_EDGE_SYNC_CONFIG")
    install -d -m 0755 "$(dirname "$CLOUDFLARE_EDGE_SYNC_BIN")" \
        "$(dirname "$CLOUDFLARE_EDGE_SYNC_SERVICE")" || return 1
    install -d -m 0750 "$config_dir" "$CLOUDFLARE_EDGE_SYNC_STATE" || return 1
    install -m 0755 "${release_dir}/crowdsec-cloudflare-worker-bouncer" \
        "$CLOUDFLARE_EDGE_SYNC_BIN" || return 1
    install -m 0600 "$config_source" "$CLOUDFLARE_EDGE_SYNC_CONFIG" || return 1
    [[ ! -e "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" \
        && ! -L "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" ]] || return "$EX_USAGE"
    timeout --signal=TERM --kill-after=5s 30s "$CLOUDFLARE_EDGE_SYNC_BIN" \
        -t -c "$CLOUDFLARE_EDGE_SYNC_CONFIG" </dev/null >/dev/null 2>&1 \
        || return "$EX_UNAVAILABLE"
    service_temp=$(mktemp) || return 1
    sed -e "s|{{BINARY}}|${CLOUDFLARE_EDGE_SYNC_BIN}|g" \
        -e "s|{{CONFIG}}|${CLOUDFLARE_EDGE_SYNC_CONFIG}|g" \
        -e "s|{{STATE_DIR}}|${CLOUDFLARE_EDGE_SYNC_STATE}|g" \
        "${cur_dir}/conf/cloudflare/crowdsec-cloudflare-worker.service" > "$service_temp" \
        || return 1
    install -m 0644 "$service_temp" "$CLOUDFLARE_EDGE_SYNC_SERVICE" || return 1
    rm -f -- "$service_temp"
    service_temp=''
    "$CLOUDFLARE_SYSTEMCTL" daemon-reload \
        && "$CLOUDFLARE_SYSTEMCTL" enable crowdsec-cloudflare-worker-bouncer \
        || return "$EX_TEMPFAIL"
    remote_mutation=1
    "$CLOUDFLARE_SYSTEMCTL" restart crowdsec-cloudflare-worker-bouncer \
        || return "$EX_TEMPFAIL"
    invocation_id=$("$CLOUDFLARE_SYSTEMCTL" show --property InvocationID --value \
        crowdsec-cloudflare-worker-bouncer) || return "$EX_TEMPFAIL"
    _cloudflare_edge_sync_wait_ready "$invocation_id" || return "$EX_TEMPFAIL"
    record_installed_version CROWDSEC_CLOUDFLARE_WORKER \
        "$CROWDSEC_CLOUDFLARE_WORKER_VER" || return 1
    committed=1
    printf 'CrowdSec Cloudflare Worker bouncer %s installed.\n' \
        "$CROWDSEC_CLOUDFLARE_WORKER_VER"
)

cloudflare_edge_sync_status() {
    printf 'Cloudflare edge sync: '
    "$CLOUDFLARE_SYSTEMCTL" is-active crowdsec-cloudflare-worker-bouncer 2>/dev/null \
        || printf 'unavailable\n'
}

cloudflare_edge_sync_inspect() {
    local invocation_id
    [[ -x "$CLOUDFLARE_EDGE_SYNC_BIN" && -f "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        && ! -L "$CLOUDFLARE_EDGE_SYNC_CONFIG" \
        && ! -e "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" \
        && ! -L "${CLOUDFLARE_EDGE_SYNC_CONFIG}.local" ]] || return "$EX_UNAVAILABLE"
    cloudflare_edge_sync_validate_config "$CLOUDFLARE_EDGE_SYNC_CONFIG" || return $?
    invocation_id=$("$CLOUDFLARE_SYSTEMCTL" show --property InvocationID --value \
        crowdsec-cloudflare-worker-bouncer) || return "$EX_UNAVAILABLE"
    _cloudflare_edge_sync_wait_ready "$invocation_id" || return "$EX_UNAVAILABLE"
}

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
        "$CLOUDFLARE_SYSTEMCTL" disable lnmp-cloudflare-proxy >/dev/null 2>&1 || true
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
    _cloudflare_proxy_render "$rules_temp" 0 "${listeners[@]}" || rc=$?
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
            && "$CLOUDFLARE_SYSTEMCTL" enable lnmp-cloudflare-proxy \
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
        || return "$EX_UNAVAILABLE"
    expected=$(mktemp) || return 1
    live=$(mktemp) || { rm -f -- "$expected"; return 1; }
    _cloudflare_proxy_render "$expected" 0 "${states[@]}" || rc=$?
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
