#!/usr/bin/env bash
# lib/crowdsec.sh — Pinned CrowdSec engine and Nginx remediation management.
# shellcheck disable=SC2154  # Version pins and cur_dir are provided by sourced files.
# Callers must also source lib/cloudflare.sh: the Central API gate reuses its
# real-IP inspection and file location.

CROWDSEC_CONFIG_DIR="${CROWDSEC_CONFIG_DIR:-/etc/crowdsec}"
CROWDSEC_DATA_DIR="${CROWDSEC_DATA_DIR:-/var/lib/crowdsec}"
CROWDSEC_PLUGIN_DIR="${CROWDSEC_PLUGIN_DIR:-/usr/local/lib/crowdsec/plugins}"
CROWDSEC_BIN="${CROWDSEC_BIN:-/usr/local/bin/crowdsec}"
CSCLI_BIN="${CSCLI_BIN:-/usr/local/bin/cscli}"
CROWDSEC_SERVICE_FILE="${CROWDSEC_SERVICE_FILE:-/etc/systemd/system/crowdsec.service}"
CROWDSEC_ROLE_FILE="${CROWDSEC_ROLE_FILE:-/var/lib/lnmp/crowdsec-role}"
CROWDSEC_LUA_DIR="${CROWDSEC_LUA_DIR:-/usr/local/lua/crowdsec}"
CROWDSEC_LUA_DATA_DIR="${CROWDSEC_LUA_DATA_DIR:-/var/lib/crowdsec/lua}"
CROWDSEC_BOUNCER_CONFIG="${CROWDSEC_BOUNCER_CONFIG:-/etc/crowdsec/bouncers/crowdsec-nginx-bouncer.conf}"
CROWDSEC_ENFORCEMENT_FILE="${CROWDSEC_ENFORCEMENT_FILE:-${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}/security/enforcement.d/crowdsec.conf}"
CROWDSEC_SYSTEMCTL="${CROWDSEC_SYSTEMCTL:-systemctl}"
CROWDSEC_NGINX_BIN="${CROWDSEC_NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
CROWDSEC_BACKUP_ROOT="${CROWDSEC_BACKUP_ROOT:-/var/backups/lnmp}"
CROWDSEC_RULES_UPDATE_SERVICE_FILE="${CROWDSEC_RULES_UPDATE_SERVICE_FILE:-/etc/systemd/system/lnmp-crowdsec-rules-update.service}"
CROWDSEC_RULES_UPDATE_TIMER_FILE="${CROWDSEC_RULES_UPDATE_TIMER_FILE:-/etc/systemd/system/lnmp-crowdsec-rules-update.timer}"
CROWDSEC_RULES_UPDATE_STATE_FILE="${CROWDSEC_RULES_UPDATE_STATE_FILE:-/var/lib/lnmp/crowdsec-rules-update.state}"
CROWDSEC_RULES_UPDATE_LOCK_FILE="${CROWDSEC_RULES_UPDATE_LOCK_FILE:-/run/lnmp/crowdsec-rules-update.lock}"

crowdsec_validate_role() {
    case "$1" in
        standalone|controller|node) return 0 ;;
        *) printf "Invalid CrowdSec role '%s'. Use standalone, controller, or node.\n" "$1" >&2; return "$EX_USAGE" ;;
    esac
}

crowdsec_validate_url() {
    local url="$1"
    python3 - "$url" <<'PY' >/dev/null 2>&1 || {
import ipaddress, sys
from urllib.parse import urlsplit
try:
    parsed = urlsplit(sys.argv[1])
    valid = (
        parsed.scheme in ("http", "https")
        and parsed.username is None
        and parsed.password is None
        and parsed.hostname is not None
        and parsed.port is not None
        and parsed.path in ("", "/")
        and not parsed.query
        and not parsed.fragment
    )
    if valid:
        ipaddress.ip_address(parsed.hostname)
except (ValueError, TypeError):
    valid = False
raise SystemExit(0 if valid else 1)
PY
        printf "Invalid LAPI URL '%s'. Use http(s)://IP-literal:port without credentials or a path.\n" \
            "$url" >&2
        return "$EX_USAGE"
    }
}

crowdsec_validate_listen() {
    local listen="$1" port
    [[ "$listen" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[1-9][0-9]{0,4}$ \
        || "$listen" =~ ^\[[0-9A-Fa-f:]+\]:[1-9][0-9]{0,4}$ ]] || {
        printf "Invalid LAPI listen address '%s'. Use IP:port.\n" "$listen" >&2
        return "$EX_USAGE"
    }
    port="${listen##*:}"
    (( port <= 65535 )) || {
        printf 'LAPI port is out of range: %s\n' "$port" >&2
        return "$EX_USAGE"
    }
}

crowdsec_validate_role_listen() {
    local role="$1" listen="$2" host kind
    crowdsec_validate_listen "$listen" || return $?
    host="${listen%:*}"
    host="${host#[}"
    host="${host%]}"
    if [[ "$role" = standalone ]]; then kind=loopback; else kind=private; fi
    python3 - "$role" "$host" <<'PY' >/dev/null 2>&1 || {
import ipaddress, sys
role, value = sys.argv[1:]
address = ipaddress.ip_address(value)
if role == "standalone":
    raise SystemExit(0 if address.is_loopback else 1)
if role == "controller":
    raise SystemExit(0 if not address.is_global and not address.is_unspecified and not address.is_multicast and not address.is_loopback and not address.is_link_local else 1)
raise SystemExit(1)
PY
        printf '%s role requires a %s LAPI address, not %s.\n' \
            "$role" "$kind" "$host" >&2
        return "$EX_USAGE"
    }
}

_crowdsec_local_url() {
    local listen="$1" host port
    host="${listen%:*}"
    port="${listen##*:}"
    case "$host" in 0.0.0.0|'[::]') host=127.0.0.1 ;; esac
    printf 'http://%s:%s' "$host" "$port"
}

crowdsec_render_config() {
    local role="$1" listen="$2" output="$3"
    crowdsec_validate_role "$role" || return $?
    [[ "$role" = node ]] || crowdsec_validate_role_listen "$role" "$listen" || return $?

    cat > "$output" <<EOF
common:
  daemonize: true
  log_media: file
  log_level: info
  log_dir: /var/log/
  log_max_size: 20
  compress_logs: true
  log_max_files: 10
config_paths:
  config_dir: ${CROWDSEC_CONFIG_DIR}/
  data_dir: ${CROWDSEC_DATA_DIR}/data/
  simulation_path: ${CROWDSEC_CONFIG_DIR}/simulation.yaml
  hub_dir: ${CROWDSEC_CONFIG_DIR}/hub/
  index_path: ${CROWDSEC_CONFIG_DIR}/hub/.index.json
  notification_dir: ${CROWDSEC_CONFIG_DIR}/notifications/
  plugin_dir: ${CROWDSEC_PLUGIN_DIR}/
crowdsec_service:
  acquisition_dir: ${CROWDSEC_CONFIG_DIR}/acquis.d
  parser_routines: 1
cscli:
  output: human
  color: auto
db_config:
  log_level: info
  type: sqlite
  db_path: ${CROWDSEC_DATA_DIR}/data/crowdsec.db
  flush:
    max_items: 5000
    max_age: 7d
plugin_config:
  user: nobody
  group: nogroup
api:
  client:
    insecure_skip_verify: false
    credentials_path: ${CROWDSEC_CONFIG_DIR}/local_api_credentials.yaml
EOF
    if [[ "$role" != node ]]; then
        cat >> "$output" <<EOF
  server:
    log_level: info
    listen_uri: ${listen}
    profiles_path: ${CROWDSEC_CONFIG_DIR}/profiles.yaml
    console_path: ${CROWDSEC_CONFIG_DIR}/console.yaml
    online_client:
      credentials_path: ${CROWDSEC_CONFIG_DIR}/online_api_credentials.yaml
      pull:
        community: false
        blocklists: false
      sharing: false
    trusted_ips:
      - 127.0.0.1
      - ::1
EOF
    fi
    cat >> "$output" <<EOF
prometheus:
  enabled: true
  level: full
  listen_addr: 127.0.0.1
  listen_port: 6060
EOF
    chmod 0600 "$output"
}

_crowdsec_render_service() {
    local output="$1"
    sed -e "s|{{CROWDSEC_BIN}}|${CROWDSEC_BIN}|g" \
        -e "s|{{CONFIG_FILE}}|${CROWDSEC_CONFIG_DIR}/config.yaml|g" \
        -e "s|{{CONFIG_DIR}}|${CROWDSEC_CONFIG_DIR}|g" \
        -e "s|{{DATA_DIR}}|${CROWDSEC_DATA_DIR}|g" \
        "${cur_dir}/conf/crowdsec/crowdsec.service" > "$output"
}

# Console sharing options are written explicitly so an upstream default change
# or a later manual registration cannot start exporting alerts implicitly.
_crowdsec_render_console() {
    local output="$1"
    printf '%s\n' \
        'share_manual_decisions: false' \
        'share_custom: false' \
        'share_tainted: false' \
        'share_context: false' > "$output" || return 1
    chmod 0600 "$output"
}

_crowdsec_run_cscli() {
    local timeout_seconds="${CROWDSEC_CSCLI_TIMEOUT_SECONDS:-120}"
    [[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || return "$EX_USAGE"
    timeout --signal=TERM --kill-after=5s "${timeout_seconds}s" \
        "$CSCLI_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" "$@" </dev/null
}

_crowdsec_copy_private_file() {
    local source="$1" target="$2"
    validate_private_file "CrowdSec credential file" "$source"
    install -m 0600 "$source" "$target"
}

_crowdsec_bouncer_key() {
    local key_file="$1" key
    if [[ -n "$key_file" ]]; then
        validate_private_file "CrowdSec bouncer key file" "$key_file"
        IFS= read -r key < "$key_file"
    else
        key=$(_crowdsec_run_cscli bouncers add "lnmp-$(hostname)" -o raw) || return 1
    fi
    [[ "$key" =~ ^[A-Za-z0-9+/=_-]{20,}$ ]] || {
        printf 'CrowdSec bouncer key is empty or malformed.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    printf '%s' "$key"
}

_crowdsec_verify_bouncer_key() {
    local api_url="${1%/}" key="$2"
    command -v curl >/dev/null 2>&1 || {
        printf 'curl is required to verify CrowdSec bouncer credentials.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    printf 'header = "X-Api-Key: %s"\n' "$key" \
        | curl -q --noproxy '*' --config - --fail --silent --show-error \
            --connect-timeout 5 --max-time 10 \
            --output /dev/null "${api_url}/v1/decisions?ip=127.0.0.1"
}

crowdsec_validate_machine_credentials_target() {
    local file="$1" expected="${2%/}"
    python3 - "$file" "$expected" <<'PY' >/dev/null 2>&1 || {
import ipaddress
import json
import re
import sys
from urllib.parse import urlsplit

key_pattern = re.compile(
    r"^(?P<indent>[ \t]*)(?P<key>url|'url'|\"url\")[ \t]*:[ \t]*(?P<value>.*)$"
)

def scalar(value):
    value = value.strip()
    if not value:
        raise ValueError("url must be a scalar")
    if value.startswith('"'):
        parsed = json.loads(value)
        if not isinstance(parsed, str):
            raise ValueError("url must be a string")
        return parsed
    if value.startswith("'"):
        if len(value) < 2 or not value.endswith("'"):
            raise ValueError("unterminated scalar")
        return value[1:-1].replace("''", "'")
    value = re.split(r"[ \t]+#", value, maxsplit=1)[0].strip()
    if not value or value[0] in "!&*|>{[":
        raise ValueError("unsupported url scalar")
    return value

def endpoint(value):
    parsed = urlsplit(value)
    if (
        parsed.scheme.lower() not in ("http", "https")
        or parsed.username is not None
        or parsed.password is not None
        or parsed.hostname is None
        or parsed.port is None
        or parsed.path not in ("", "/")
        or parsed.query
        or parsed.fragment
    ):
        raise ValueError("invalid endpoint")
    address = ipaddress.ip_address(parsed.hostname)
    return parsed.scheme.lower(), address.version, address.compressed, parsed.port

urls = []
with open(sys.argv[1], encoding="utf-8") as stream:
    for line in stream:
        match = key_pattern.match(line.rstrip("\r\n"))
        if not match:
            continue
        if match.group("indent"):
            raise ValueError("nested url key")
        urls.append(scalar(match.group("value")))

if len(urls) != 1 or endpoint(urls[0]) != endpoint(sys.argv[2]):
    raise ValueError("credential endpoint mismatch")
PY
        printf 'CrowdSec machine credentials must contain exactly one top-level url targeting the selected --lapi-url.\n' >&2
        return "$EX_USAGE"
    }
}

_crowdsec_install_engine_files() {
    local release_dir="$1" role="$2" listen="$3" machine_credentials="$4"
    local config_file="${CROWDSEC_CONFIG_DIR}/config.yaml" file plugin name

    install -d -m 0750 "$CROWDSEC_CONFIG_DIR" "${CROWDSEC_CONFIG_DIR}/acquis.d" \
        "${CROWDSEC_CONFIG_DIR}/hub" "${CROWDSEC_CONFIG_DIR}/notifications" || return 1
    install -d -m 0750 "${CROWDSEC_DATA_DIR}/data" "$CROWDSEC_PLUGIN_DIR" || return 1
    install -m 0755 "${release_dir}/cmd/crowdsec/crowdsec" "$CROWDSEC_BIN" || return 1
    install -m 0755 "${release_dir}/cmd/crowdsec-cli/cscli" "$CSCLI_BIN" || return 1

    cp -a "${release_dir}/config/patterns" "$CROWDSEC_CONFIG_DIR/" || return 1
    for file in simulation.yaml online_api_credentials.yaml; do
        install -m 0600 "${release_dir}/config/${file}" "${CROWDSEC_CONFIG_DIR}/${file}" \
            || return 1
    done
    _crowdsec_render_console "${CROWDSEC_CONFIG_DIR}/console.yaml" || return 1
    install -m 0644 "${cur_dir}/conf/crowdsec/profiles.yaml" \
        "${CROWDSEC_CONFIG_DIR}/profiles.yaml" || return 1
    install -m 0644 "${cur_dir}/conf/crowdsec/nginx.yaml" \
        "${CROWDSEC_CONFIG_DIR}/acquis.d/nginx.yaml" || return 1
    install -m 0644 "${cur_dir}/conf/crowdsec/appsec.yaml" \
        "${CROWDSEC_CONFIG_DIR}/acquis.d/appsec.yaml" || return 1
    crowdsec_render_config "$role" "$listen" "$config_file" || return $?
    if [[ "$role" = node ]]; then
        _crowdsec_copy_private_file "$machine_credentials" \
            "${CROWDSEC_CONFIG_DIR}/local_api_credentials.yaml" || return $?
    fi

    for name in http slack splunk email sentinel file; do
        plugin="${release_dir}/cmd/notification-${name}/notification-${name}"
        [[ -f "$plugin" ]] || continue
        install -m 0755 "$plugin" "${CROWDSEC_PLUGIN_DIR}/notification-${name}" || return 1
        install -m 0600 "${release_dir}/cmd/notification-${name}/${name}.yaml" \
            "${CROWDSEC_CONFIG_DIR}/notifications/${name}.yaml" || return 1
    done
    _crowdsec_render_service "$CROWDSEC_SERVICE_FILE" || return 1
    chmod 0644 "$CROWDSEC_SERVICE_FILE" || return 1
}

_crowdsec_required_hub_parsers() {
    printf '%s\n' crowdsecurity/syslog-logs
}

_crowdsec_required_hub_collections() {
    printf '%s\n' \
        crowdsecurity/nginx \
        crowdsecurity/appsec-virtual-patching \
        crowdsecurity/appsec-generic-rules \
        crowdsecurity/appsec-wordpress \
        crowdsecurity/wordpress \
        crowdsecurity/whitelist-good-actors
}

_crowdsec_install_hub() {
    local collection parser
    local -a parsers=() collections=()
    mapfile -t parsers < <(_crowdsec_required_hub_parsers)
    mapfile -t collections < <(_crowdsec_required_hub_collections)
    CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 _crowdsec_run_cscli hub update \
        || return "$EX_TEMPFAIL"
    for parser in "${parsers[@]}"; do
        CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 \
            _crowdsec_run_cscli parsers install "$parser" \
            || return "$EX_TEMPFAIL"
    done
    for collection in "${collections[@]}"; do
        CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 \
            _crowdsec_run_cscli collections install "$collection" \
            || return "$EX_TEMPFAIL"
    done
}

_crowdsec_reconcile_required_hub_content() {
    local item missing name type
    missing=$(_crowdsec_missing_required_hub_content) || return "$EX_UNAVAILABLE"
    while IFS=: read -r type name; do
        [[ -n "$type" && -n "$name" ]] || continue
        case "$type" in
            parsers) item=parsers ;;
            collections) item=collections ;;
            *) return "$EX_UNAVAILABLE" ;;
        esac
        CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 \
            _crowdsec_run_cscli "$item" install "$name" \
            || return "$EX_TEMPFAIL"
    done <<< "$missing"
}

_crowdsec_lua_cjson_dir() {
    lua_cjson_51_dir
}

_crowdsec_reload_nginx() {
    nginx_reload_wait "$CROWDSEC_SYSTEMCTL" nginx \
        "${CROWDSEC_NGINX_PID_FILE:-}" \
        "${CROWDSEC_PROC_ROOT:-/proc}" \
        "${CROWDSEC_RELOAD_WAIT_SECONDS:-15}"
}


_crowdsec_install_bouncer() {
    local source_dir="$1" api_url="$2" key="$3" appsec="$4" lua_cjson_dir="$5"
    local config_dir enforcement_dir
    [[ -f "${lua_cjson_dir}/cjson.so" ]] || {
        printf 'Lua cjson module is unavailable: %s/cjson.so\n' "$lua_cjson_dir" >&2
        return "$EX_UNAVAILABLE"
    }
    config_dir=$(dirname "$CROWDSEC_BOUNCER_CONFIG") || return 1
    enforcement_dir=$(dirname "$CROWDSEC_ENFORCEMENT_FILE") || return 1

    install -d -m 0750 "$config_dir" || return 1
    install -d -m 0755 "$CROWDSEC_LUA_DIR" "${CROWDSEC_LUA_DATA_DIR}/templates" \
        "$enforcement_dir" || return 1
    cp -a "${source_dir}/lua-mod/lib/." "$CROWDSEC_LUA_DIR/" || return 1
    install -m 0644 "${source_dir}/lua-mod/templates/ban.html" \
        "${CROWDSEC_LUA_DATA_DIR}/templates/ban.html" || return 1
    install -m 0644 "${source_dir}/lua-mod/templates/captcha.html" \
        "${CROWDSEC_LUA_DATA_DIR}/templates/captcha.html" || return 1
    cat > "$CROWDSEC_BOUNCER_CONFIG" <<EOF
ENABLED=true
API_URL=${api_url}
API_KEY=${key}
USE_TLS_AUTH=false
CACHE_EXPIRATION=1
BOUNCING_ON_TYPE=all
FALLBACK_REMEDIATION=ban
REQUEST_TIMEOUT=3000
UPDATE_FREQUENCY=10
ENABLE_INTERNAL=false
MODE=stream
SCENARIOS_CONTAINING=
SCENARIOS_NOT_CONTAINING=
EXCLUDE_LOCATION=
BAN_TEMPLATE_PATH=${CROWDSEC_LUA_DATA_DIR}/templates/ban.html
REDIRECT_LOCATION=
RET_CODE=403
CAPTCHA_PROVIDER=
SECRET_KEY=
SITE_KEY=
CAPTCHA_TEMPLATE_PATH=${CROWDSEC_LUA_DATA_DIR}/templates/captcha.html
CAPTCHA_EXPIRATION=3600
APPSEC_URL=${appsec}
APPSEC_FAILURE_ACTION=passthrough
APPSEC_CONNECT_TIMEOUT=100
APPSEC_SEND_TIMEOUT=100
APPSEC_PROCESS_TIMEOUT=1000
ALWAYS_SEND_TO_APPSEC=false
APPSEC_DROP_UNREADABLE_BODY=false
SSL_VERIFY=true
EOF
    chmod 0600 "$CROWDSEC_BOUNCER_CONFIG" || return 1
    sed -e "s|{{BOUNCER_VERSION}}|${CROWDSEC_NGINX_BOUNCER_VER}|g" \
        -e "s|{{LUA_CJSON_DIR}}|${lua_cjson_dir}|g" \
        "${cur_dir}/conf/nginx/crowdsec_enforcement.conf" > "$CROWDSEC_ENFORCEMENT_FILE" \
        || return 1
    chmod 0644 "$CROWDSEC_ENFORCEMENT_FILE" || return 1
}

crowdsec_validate_node_cidr() {
    local value="$1"
    python3 - "$value" <<'PY' >/dev/null 2>&1 || {
import ipaddress, sys
network = ipaddress.ip_network(sys.argv[1], strict=False)
if (
    network.prefixlen == 0
    or network.is_global
    or network.is_unspecified
    or network.is_multicast
    or network.is_loopback
    or network.is_link_local
):
    raise SystemExit(1)
PY
        printf 'Invalid controller node CIDR: %s\n' "$value" >&2
        return "$EX_USAGE"
    }
}

_crowdsec_controller_firewall_preflight() {
    local listen="$1" host status cidr version
    shift
    (( $# > 0 )) || {
        printf 'Controller role requires at least one --controller-node CIDR.\n' >&2
        return "$EX_USAGE"
    }
    command -v ufw >/dev/null 2>&1 || {
        printf 'Controller role requires an active UFW firewall for source-restricted LAPI access.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    status=$(LC_ALL=C ufw status verbose 2>/dev/null) || return "$EX_UNAVAILABLE"
    if ! grep -Fq 'Status: active' <<< "$status" \
            || ! grep -Eq 'Default: deny \(incoming\)' <<< "$status"; then
        printf 'Controller role requires active UFW with default-deny incoming policy.\n' >&2
        return "$EX_UNAVAILABLE"
    fi
    host="${listen%:*}"
    host="${host#[}"
    host="${host%]}"
    for cidr in "$@"; do
        crowdsec_validate_node_cidr "$cidr" || return $?
        version=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_network(sys.argv[1], strict=False).version)' "$cidr")
        if [[ "$host" = *:* && "$version" != 6 ]] || [[ "$host" != *:* && "$version" != 4 ]]; then
            printf 'Controller listener and node CIDR address families differ: %s, %s\n' \
                "$listen" "$cidr" >&2
            return "$EX_USAGE"
        fi
    done
}

_crowdsec_ufw_insert() {
    local output
    output=$(LC_ALL=C ufw "$@" 2>&1) || {
        printf 'Failed to insert a CrowdSec controller UFW rule.\n' >&2
        return "$EX_TEMPFAIL"
    }
    if grep -Fqi 'Skipping' <<< "$output"; then
        printf 'An equivalent UFW rule already exists; refusing to reorder or own it.\n' >&2
        return "$EX_USAGE"
    fi
}

_crowdsec_controller_firewall_verify() {
    local expected_allows="$1" status managed first last total deny_count expected_last
    status=$(LC_ALL=C ufw status numbered 2>/dev/null) || return "$EX_TEMPFAIL"
    managed=$(grep -F 'lnmp-crowdsec-controller' <<< "$status" || true)
    total=$(grep -Fc 'lnmp-crowdsec-controller' <<< "$status")
    deny_count=$(grep -Fc 'lnmp-crowdsec-controller-deny' <<< "$status")
    [[ "$total" = "$((expected_allows + 1))" && "$deny_count" = 1 ]] || {
        printf 'CrowdSec controller UFW rule count verification failed.\n' >&2
        return "$EX_TEMPFAIL"
    }
    first=$(head -n 1 <<< "$managed")
    last=$(tail -n 1 <<< "$managed")
    expected_last=$((expected_allows + 1))
    [[ "$first" =~ ^[[:space:]]*\[[[:space:]]*1\] \
        && "$last" =~ ^[[:space:]]*\[[[:space:]]*${expected_last}\] \
        && "$last" = *'lnmp-crowdsec-controller-deny'* ]] || {
        printf 'CrowdSec controller UFW rule ordering verification failed.\n' >&2
        return "$EX_TEMPFAIL"
    }
}

_crowdsec_record_firewall_owner() {
    local path="$1" value="$2" append="$3"
    python3 - "$path" "$value" "$append" <<'PY'
import os, sys
path, value, append = sys.argv[1:]
flags = os.O_WRONLY | os.O_CREAT | (os.O_APPEND if append == "yes" else os.O_TRUNC)
fd = os.open(path, flags, 0o600)
try:
    os.fchmod(fd, 0o600)
    os.write(fd, (value + "\n").encode())
    os.fsync(fd)
finally:
    os.close(fd)
directory = os.open(os.path.dirname(path), os.O_RDONLY)
try:
    os.fsync(directory)
finally:
    os.close(directory)
PY
}

_crowdsec_ufw_insert_owned() (
    local kind="$1" state_dir="$2" host="$3" port="$4" cidr="${5:-}"
    local pending_signal=0 delete_rc=0 record_failed=0
    trap 'pending_signal=130' INT
    trap 'pending_signal=143' TERM
    export CROWDSEC_UFW_OWNER_PID="$BASHPID"

    if [[ "$kind" = deny ]]; then
        _crowdsec_ufw_insert insert 1 deny proto tcp from any to "$host" port "$port" \
            comment 'lnmp-crowdsec-controller-deny' || return $?
        if ! _crowdsec_record_firewall_owner "${state_dir}/deny" owned no 2>/dev/null; then
            record_failed=1
            ufw --force delete deny proto tcp from any to "$host" port "$port" \
                >/dev/null 2>&1 || delete_rc=1
        fi
    else
        _crowdsec_ufw_insert insert 1 allow proto tcp from "$cidr" to "$host" port "$port" \
            comment 'lnmp-crowdsec-controller' || return $?
        if ! _crowdsec_record_firewall_owner "${state_dir}/allows" "$cidr" yes 2>/dev/null; then
            record_failed=1
            ufw --force delete allow proto tcp from "$cidr" to "$host" port "$port" \
                >/dev/null 2>&1 || delete_rc=1
        fi
    fi
    if (( delete_rc != 0 )); then
        printf 'Failed to record or remove a newly inserted CrowdSec UFW rule.\n' >&2
        return "$EX_TEMPFAIL"
    fi
    if (( record_failed != 0 )); then
        printf 'Failed to record CrowdSec UFW rule ownership; insertion was reverted.\n' >&2
        return "$EX_TEMPFAIL"
    fi
    (( pending_signal == 0 )) || return "$pending_signal"
)

_crowdsec_controller_firewall_add() {
    local listen="$1" state_dir="$2" host port cidr
    shift 2
    host="${listen%:*}"
    host="${host#[}"
    host="${host%]}"
    port="${listen##*:}"
    install -d -m 0700 "$state_dir" || return 1
    _crowdsec_ufw_insert_owned deny "$state_dir" "$host" "$port" || return $?
    for cidr in "$@"; do
        _crowdsec_ufw_insert_owned allow "$state_dir" "$host" "$port" "$cidr" || return $?
    done
    _crowdsec_controller_firewall_verify "$#" || return $?
}

_crowdsec_controller_firewall_remove() {
    local listen="$1" state_dir="$2" host port cidr rc=0
    host="${listen%:*}"
    host="${host#[}"
    host="${host%]}"
    port="${listen##*:}"
    if [[ -r "${state_dir}/allows" ]]; then
        while IFS= read -r cidr; do
            ufw --force delete allow proto tcp from "$cidr" to "$host" port "$port" \
                >/dev/null 2>&1 || rc=1
        done < "${state_dir}/allows"
    fi
    if [[ -f "${state_dir}/deny" ]]; then
        ufw --force delete deny proto tcp from any to "$host" port "$port" \
            >/dev/null 2>&1 || rc=1
    fi
    (( rc == 0 )) || {
        printf 'Failed to remove one or more CrowdSec controller UFW rules.\n' >&2
        return "$EX_TEMPFAIL"
    }
}

_crowdsec_install_preflight() {
    local role="$1" machine_credentials="$2" bouncer_key_file="$3" lapi_url="${4:-}" target
    [[ "$(uname -m)" = x86_64 ]] || {
        printf 'CrowdSec pinned release binary supports x86_64 only; refusing an architecture gap.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -x "$CROWDSEC_NGINX_BIN" ]] || {
        printf 'Nginx binary is unavailable: %s\n' "$CROWDSEC_NGINX_BIN" >&2
        return "$EX_UNAVAILABLE"
    }
    "$CROWDSEC_NGINX_BIN" -V 2>&1 | grep -q 'lua-nginx-module' || {
        printf '%s\n' "Nginx lacks the Lua module. Set Enable_Nginx_Lua='y' and run an explicit Nginx install/upgrade first." >&2
        return "$EX_UNAVAILABLE"
    }
    "$CROWDSEC_NGINX_BIN" -t >/dev/null 2>&1 || {
        printf 'Existing Nginx configuration is invalid; refusing CrowdSec installation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$CROWDSEC_SYSTEMCTL" is-active --quiet nginx || {
        printf 'Nginx service is not active; refusing CrowdSec installation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    for target in "$CROWDSEC_CONFIG_DIR" "$CROWDSEC_DATA_DIR" "$CROWDSEC_PLUGIN_DIR" \
            "$CROWDSEC_BIN" "$CSCLI_BIN" "$CROWDSEC_SERVICE_FILE" "$CROWDSEC_ROLE_FILE" \
            "$CROWDSEC_LUA_DIR" "$CROWDSEC_LUA_DATA_DIR" "$CROWDSEC_BOUNCER_CONFIG" \
            "$CROWDSEC_ENFORCEMENT_FILE"; do
        [[ ! -e "$target" && ! -L "$target" ]] || {
            printf 'CrowdSec managed target already exists; refusing overwrite: %s\n' "$target" >&2
            return "$EX_USAGE"
        }
    done
    if read_installed_version CROWDSEC >/dev/null 2>&1 \
            || read_installed_version CROWDSEC_NGINX_BOUNCER >/dev/null 2>&1; then
        printf 'CrowdSec installed-version state already exists; refusing overwrite.\n' >&2
        return "$EX_USAGE"
    fi
    if [[ "$role" = node ]]; then
        [[ -n "$machine_credentials" && -n "$bouncer_key_file" ]] || {
            printf 'Node role requires --machine-credentials and --bouncer-key-file.\n' >&2
            return "$EX_USAGE"
        }
        validate_private_file "CrowdSec machine credentials" "$machine_credentials" || return $?
        crowdsec_validate_machine_credentials_target "$machine_credentials" "$lapi_url" \
            || return $?
    fi
    [[ -z "$bouncer_key_file" ]] \
        || validate_private_file "CrowdSec bouncer key file" "$bouncer_key_file"
}

_crowdsec_install_dependencies() {
    if dpkg-query -W -f='${Status}' lua-cjson 2>/dev/null | grep -Fq 'install ok installed'; then
        return 0
    fi
    command -v apt-get >/dev/null 2>&1 || {
        printf 'lua-cjson is required for the CrowdSec Nginx bouncer.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    wait_apt_lock
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends lua-cjson </dev/null
}

_crowdsec_remove_install() {
    local cleanup_failed=0 nginx_changed=0
    if [[ -e "$CROWDSEC_SERVICE_FILE" || -L "$CROWDSEC_SERVICE_FILE" ]]; then
        "$CROWDSEC_SYSTEMCTL" stop crowdsec >/dev/null 2>&1 || return 1
        "$CROWDSEC_SYSTEMCTL" disable crowdsec >/dev/null 2>&1 || cleanup_failed=1
    fi
    if [[ -e "$CROWDSEC_ENFORCEMENT_FILE" || -L "$CROWDSEC_ENFORCEMENT_FILE" \
            || -e "$CROWDSEC_LUA_DIR" || -L "$CROWDSEC_LUA_DIR" \
            || -e "$CROWDSEC_LUA_DATA_DIR" || -L "$CROWDSEC_LUA_DATA_DIR" ]]; then
        nginx_changed=1
    fi
    rm -rf -- "$CROWDSEC_CONFIG_DIR" "$CROWDSEC_DATA_DIR" "$CROWDSEC_PLUGIN_DIR" \
        "$CROWDSEC_LUA_DIR" "$CROWDSEC_LUA_DATA_DIR" || cleanup_failed=1
    rm -f -- "$CROWDSEC_BIN" "$CSCLI_BIN" "$CROWDSEC_SERVICE_FILE" \
        "$CROWDSEC_ROLE_FILE" "$CROWDSEC_ENFORCEMENT_FILE" || cleanup_failed=1
    "$CROWDSEC_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || cleanup_failed=1
    if (( nginx_changed != 0 )); then
        "$CROWDSEC_NGINX_BIN" -t >/dev/null 2>&1 \
            && "$CROWDSEC_SYSTEMCTL" reload nginx >/dev/null 2>&1 \
            && "$CROWDSEC_SYSTEMCTL" is-active --quiet nginx \
            || cleanup_failed=1
    fi
    (( cleanup_failed == 0 ))
}

crowdsec_install() (
    local role="$1" listen="$2" lapi_url="$3" machine_credentials="$4" bouncer_key_file="$5"
    shift 5
    local controller_nodes=("$@")
    local archive release_tmp='' release_dir bouncer_tmp='' bouncer_dir key api_url rc=0
    local credential_tmp='' machine_snapshot='' bouncer_snapshot='' lua_cjson_dir=''
    local firewall_state='' mutation_started=0 firewall_started=0 committed=0

    # shellcheck disable=SC2329  # Invoked indirectly by the EXIT trap.
    _crowdsec_install_exit() {
        local exit_code=$? cleanup_failed=0
        trap - EXIT INT TERM
        [[ -z "$release_tmp" ]] || rm -rf -- "$release_tmp"
        [[ -z "$bouncer_tmp" ]] || rm -rf -- "$bouncer_tmp"
        [[ -z "$credential_tmp" ]] || rm -rf -- "$credential_tmp"
        if (( mutation_started != 0 && committed == 0 )); then
            _crowdsec_remove_install || cleanup_failed=1
            remove_installed_version CROWDSEC >/dev/null 2>&1 || cleanup_failed=1
            remove_installed_version CROWDSEC_NGINX_BOUNCER >/dev/null 2>&1 \
                || cleanup_failed=1
            if (( firewall_started != 0 )); then
                _crowdsec_controller_firewall_remove "$listen" "$firewall_state" \
                    || cleanup_failed=1
            fi
        fi
        [[ -z "$firewall_state" ]] || rm -rf -- "$firewall_state"
        if (( cleanup_failed != 0 )); then
            printf '%s\n' \
                'CrowdSec installation rollback failed; inspect CrowdSec, Nginx, version state, and UFW before retrying.' >&2
            exit "$EX_TEMPFAIL"
        fi
        exit "$exit_code"
    }
    trap _crowdsec_install_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    crowdsec_validate_role "$role" || return $?
    if [[ "$role" = node ]]; then
        crowdsec_validate_url "$lapi_url" || return $?
    else
        crowdsec_validate_role_listen "$role" "$listen" || return $?
    fi
    vhost_security_require_ready || return $?
    credential_tmp=$(mktemp -d) || return 1
    chmod 0700 "$credential_tmp" || return 1
    if [[ -n "$machine_credentials" ]]; then
        machine_snapshot="${credential_tmp}/machine-credentials.yaml"
        snapshot_private_file "CrowdSec machine credentials" "$machine_credentials" \
            "$machine_snapshot" || return $?
    fi
    if [[ -n "$bouncer_key_file" ]]; then
        bouncer_snapshot="${credential_tmp}/bouncer-key"
        snapshot_private_file "CrowdSec bouncer key file" "$bouncer_key_file" \
            "$bouncer_snapshot" || return $?
    fi
    machine_credentials="$machine_snapshot"
    bouncer_key_file="$bouncer_snapshot"
    _crowdsec_install_preflight "$role" "$machine_credentials" "$bouncer_key_file" "$lapi_url" \
        || return $?
    if [[ "$role" = controller ]]; then
        _crowdsec_controller_firewall_preflight "$listen" "${controller_nodes[@]}" || return $?
    elif (( ${#controller_nodes[@]} != 0 )); then
        printf '%s\n' '--controller-node is valid only for controller role.' >&2
        return "$EX_USAGE"
    fi

    download_src "CrowdSec ${CROWDSEC_VER}" "$CROWDSEC_URL" "$CROWDSEC_SHA256" || return $?
    download_src "CrowdSec Nginx bouncer ${CROWDSEC_NGINX_BOUNCER_VER}" \
        "$CROWDSEC_NGINX_BOUNCER_URL" "$CROWDSEC_NGINX_BOUNCER_SHA256" || return $?
    archive="${LNMP_SOURCE_CACHE_ROOT}/$(basename "$CROWDSEC_URL")"
    release_tmp=$(mktemp -d) || return 1
    bouncer_tmp=$(mktemp -d) || return 1
    tar -xzf "$archive" -C "$release_tmp" || return 1
    tar -xzf "${LNMP_SOURCE_CACHE_ROOT}/$(basename "$CROWDSEC_NGINX_BOUNCER_URL")" -C "$bouncer_tmp" \
        || return 1
    release_dir="${release_tmp}/crowdsec-v${CROWDSEC_VER}"
    bouncer_dir="${bouncer_tmp}/crowdsec-nginx-bouncer-v${CROWDSEC_NGINX_BOUNCER_VER}"
    [[ -x "${release_dir}/cmd/crowdsec/crowdsec" && -d "${bouncer_dir}/lua-mod/lib" ]] || {
        printf 'Pinned CrowdSec archive layout is invalid.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    _crowdsec_install_dependencies || return $?
    lua_cjson_dir=$(_crowdsec_lua_cjson_dir) || return $?

    mutation_started=1
    if [[ "$role" = controller ]]; then
        firewall_state=$(mktemp -d) || return 1
        chmod 0700 "$firewall_state"
        firewall_started=1
        _crowdsec_controller_firewall_add "$listen" "$firewall_state" \
            "${controller_nodes[@]}" || return $?
    fi
    _crowdsec_install_engine_files "$release_dir" "$role" "$listen" "$machine_credentials" || rc=$?
    (( rc != 0 )) || _crowdsec_install_hub || rc=$?
    if (( rc == 0 )) && [[ "$role" != node ]]; then
        _crowdsec_run_cscli machines add -a >/dev/null || rc=$?
    fi
    if (( rc == 0 )); then
        if "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
                && "$CROWDSEC_SYSTEMCTL" daemon-reload \
                && "$CROWDSEC_SYSTEMCTL" enable crowdsec \
                && "$CROWDSEC_SYSTEMCTL" restart crowdsec \
                && "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec \
                && _crowdsec_run_cscli lapi status >/dev/null; then
            rc=0
        else
            rc=$?
        fi
    fi
    if (( rc == 0 )); then
        key=$(_crowdsec_bouncer_key "$bouncer_key_file") || rc=$?
    fi
    if (( rc == 0 )); then
        if [[ "$role" = node ]]; then
            api_url="$lapi_url"
        else
            api_url=$(_crowdsec_local_url "$listen")
        fi
        _crowdsec_verify_bouncer_key "$api_url" "$key" || rc=$?
    fi
    if (( rc == 0 )); then
        _crowdsec_install_bouncer "$bouncer_dir" "$api_url" "$key" \
            'http://127.0.0.1:7422' "$lua_cjson_dir" || rc=$?
    fi
    if (( rc == 0 )); then
        if "$CROWDSEC_NGINX_BIN" -t \
                && _crowdsec_reload_nginx; then
            rc=0
        else
            rc=$?
        fi
    fi
    if (( rc != 0 )); then
        printf 'CrowdSec installation failed; new files were removed and Nginx was restored.\n' >&2
        return "$rc"
    fi

    install -d -m 0755 "$(dirname "$CROWDSEC_ROLE_FILE")" || return 1
    printf '%s\n' "$role" > "$CROWDSEC_ROLE_FILE" || return 1
    chmod 0644 "$CROWDSEC_ROLE_FILE" || return 1
    record_installed_version CROWDSEC "$CROWDSEC_VER" || return 1
    record_installed_version CROWDSEC_NGINX_BOUNCER "$CROWDSEC_NGINX_BOUNCER_VER" || return 1
    committed=1
    printf 'CrowdSec %s installed with role %s.\n' "$CROWDSEC_VER" "$role"
)

_crowdsec_missing_required_hub_content() {
    local collection parser
    local -a parsers=() collections=() required=()
    mapfile -t parsers < <(_crowdsec_required_hub_parsers)
    mapfile -t collections < <(_crowdsec_required_hub_collections)
    for parser in "${parsers[@]}"; do
        required+=("parsers:${parser}")
    done
    for collection in "${collections[@]}"; do
        required+=("collections:${collection}")
    done
    _crowdsec_run_cscli hub list --status installed --full -o raw \
        | python3 -c '
import csv
import sys

required = {
    tuple(item.split(":", 1))
    for item in sys.argv[1:]
}
installed = {
    (row.get("type", ""), row.get("name", ""))
    for row in csv.DictReader(sys.stdin)
}
for item_type, name in sorted(required - installed):
    print(f"{item_type}:{name}")
' "${required[@]}"
}

_crowdsec_validate_required_hub_content() {
    local item missing
    missing=$(_crowdsec_missing_required_hub_content) || return "$EX_UNAVAILABLE"
    [[ -z "$missing" ]] && return 0
    while IFS= read -r item; do
        printf 'Required CrowdSec Hub content is missing: %s\n' "${item#*:}" >&2
    done <<< "$missing"
    return "$EX_UNAVAILABLE"
}

# Take the non-blocking lock shared by every transaction that rewrites the
# CrowdSec configuration tree (rule update, repair, Central API change). The
# descriptor stays open in the calling subshell until it exits.
_crowdsec_config_lock() {
    local busy_message="$1" lock_dir
    command -v flock >/dev/null 2>&1 || {
        printf 'flock is required for CrowdSec configuration transactions.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    lock_dir=$(dirname "$CROWDSEC_RULES_UPDATE_LOCK_FILE") || return 1
    [[ ! -e "$lock_dir" || -d "$lock_dir" && ! -L "$lock_dir" ]] \
        || return "$EX_UNAVAILABLE"
    install -d -m 0755 "$lock_dir" || return 1
    exec 9> "$CROWDSEC_RULES_UPDATE_LOCK_FILE" || return 1
    flock -n 9 || {
        printf '%s\n' "$busy_message" >&2
        return "$EX_TEMPFAIL"
    }
}

_crowdsec_rules_state_value() {
    local key="$1"
    [[ -r "$CROWDSEC_RULES_UPDATE_STATE_FILE" ]] || return 1
    awk -F= -v key="$key" '$1 == key { print substr($0, length(key) + 2); exit }' \
        "$CROWDSEC_RULES_UPDATE_STATE_FILE"
}

_crowdsec_rules_state_write() {
    local result="$1" attempt="$2" success="$3" backup="$4" index_hash="$5" role="$6"
    local state_dir tmp
    state_dir=$(dirname "$CROWDSEC_RULES_UPDATE_STATE_FILE") || return 1
    install -d -m 0755 "$state_dir" || return 1
    tmp=$(mktemp "${CROWDSEC_RULES_UPDATE_STATE_FILE}.tmp.XXXXXX") || return 1
    if ! printf '%s\n' \
            "result=${result}" \
            "role=${role}" \
            "last_attempt=${attempt}" \
            "last_success=${success}" \
            "backup=${backup}" \
            "hub_index_sha256=${index_hash}" > "$tmp" \
            || ! chmod 0600 "$tmp" \
            || ! mv -f -- "$tmp" "$CROWDSEC_RULES_UPDATE_STATE_FILE"; then
        rm -f -- "$tmp"
        return 1
    fi
}

_crowdsec_restore_rules() {
    local backup_dir="$1"
    if "$CROWDSEC_SYSTEMCTL" stop crowdsec \
            && ! "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec \
            && rm -rf -- "$CROWDSEC_CONFIG_DIR" "$CROWDSEC_DATA_DIR" \
            && cp -a "${backup_dir}/config" "$CROWDSEC_CONFIG_DIR" \
            && cp -a "${backup_dir}/data" "$CROWDSEC_DATA_DIR" \
            && "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
            && "$CROWDSEC_SYSTEMCTL" start crowdsec \
            && "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec \
            && _crowdsec_run_cscli lapi status >/dev/null; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        printf 'CrowdSec rule update failed and was rolled back. Backup: %s\n' \
            "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'CrowdSec rule update failed; rollback health verification also failed. Backup: %s\n' \
        "$backup_dir" >&2
    return 1
}

crowdsec_rules_update() (
    local backup_dir='' committed=0 index_path="${CROWDSEC_CONFIG_DIR}/hub/.index.json"
    local index_changed=0 index_hash='' last_success='' mutation_started=0
    local new_index='' old_index='' probe_started=0 role='' service_stopped=0
    local state_attempt='' state_result=failed
    local state_started=0 lock_dir

    # shellcheck disable=SC2329  # Invoked indirectly by the EXIT trap.
    _crowdsec_rules_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        if (( probe_started != 0 && committed == 0 )); then
            cp -p -- "$old_index" "$index_path" || exit_code=$EX_TEMPFAIL
        fi
        if (( mutation_started != 0 && committed == 0 )); then
            if _crowdsec_restore_rules "$backup_dir"; then
                state_result=rolled-back
            else
                state_result=rollback-failed
                exit_code=$EX_TEMPFAIL
            fi
        elif (( service_stopped != 0 && committed == 0 )); then
            if "$CROWDSEC_SYSTEMCTL" start crowdsec \
                    && "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec \
                    && _crowdsec_run_cscli lapi status >/dev/null; then
                printf 'failed\n' > "${backup_dir}/status"
            else
                printf 'rollback-failed\n' > "${backup_dir}/status"
                state_result=rollback-failed
                exit_code=$EX_TEMPFAIL
            fi
            chmod 0600 "${backup_dir}/status"
        fi
        rm -f -- "$old_index" "$new_index"
        if (( state_started != 0 )); then
            [[ "$state_result" != running ]] || state_result=failed
            if [[ -f "$index_path" && ! -L "$index_path" ]]; then
                index_hash=$(sha256sum "$index_path" | awk '{print $1}') || index_hash=''
            fi
            if [[ "$state_result" = current || "$state_result" = updated ]]; then
                last_success="$state_attempt"
            fi
            _crowdsec_rules_state_write "$state_result" "$state_attempt" "$last_success" \
                "${backup_dir:--}" "$index_hash" "$role" || {
                (( exit_code != 0 )) || exit_code=1
            }
        fi
        exit "$exit_code"
    }
    trap _crowdsec_rules_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    command -v flock >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1 || {
        printf 'flock and sha256sum are required for CrowdSec rule updates.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    _crowdsec_config_lock 'Another CrowdSec rule update is already running.' \
        || return $?
    lock_dir=$(dirname "$CROWDSEC_RULES_UPDATE_LOCK_FILE") || return 1

    [[ -x "$CSCLI_BIN" && -x "$CROWDSEC_BIN" \
        && -f "${CROWDSEC_CONFIG_DIR}/config.yaml" \
        && -d "${CROWDSEC_CONFIG_DIR}/hub" \
        && ! -L "$CROWDSEC_CONFIG_DIR" \
        && ! -L "${CROWDSEC_CONFIG_DIR}/hub" \
        && -f "$index_path" \
        && ! -L "$index_path" \
        && -d "$CROWDSEC_DATA_DIR" \
        && ! -L "$CROWDSEC_DATA_DIR" \
        && -f "$CROWDSEC_ROLE_FILE" \
        && ! -L "$CROWDSEC_ROLE_FILE" ]] || return "$EX_UNAVAILABLE"
    IFS= read -r role < "$CROWDSEC_ROLE_FILE"
    crowdsec_validate_role "$role" >/dev/null 2>&1 || return "$EX_UNAVAILABLE"
    "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
        || return "$EX_UNAVAILABLE"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_UNAVAILABLE"
    _crowdsec_run_cscli lapi status >/dev/null || return "$EX_UNAVAILABLE"

    state_attempt=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
    last_success=$(_crowdsec_rules_state_value last_success 2>/dev/null || true)
    state_started=1
    state_result=running
    _crowdsec_rules_state_write "$state_result" "$state_attempt" "$last_success" \
        - "$(sha256sum "$index_path" | awk '{print $1}')" "$role" || return 1

    old_index=$(mktemp "${lock_dir}/crowdsec-index-old.XXXXXX") || return 1
    new_index=$(mktemp "${lock_dir}/crowdsec-index-new.XXXXXX") || return 1
    chmod 0600 "$old_index" "$new_index" || return 1
    cp -p -- "$index_path" "$old_index" || return 1
    probe_started=1
    CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 _crowdsec_run_cscli hub update \
        || return "$EX_TEMPFAIL"
    if cmp -s "$old_index" "$index_path"; then
        probe_started=0
        if _crowdsec_validate_required_hub_content >/dev/null 2>&1; then
            committed=1
            state_result=current
            printf 'CrowdSec Hub content is already current; service was not stopped.\n'
            return 0
        fi
    else
        cp -p -- "$index_path" "$new_index" || return 1
        cp -p -- "$old_index" "$index_path" || return 1
        probe_started=0
        index_changed=1
    fi

    install -d -m 0700 "$CROWDSEC_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CROWDSEC_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-crowdsec-rules-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir" || return 1
    printf 'pending\n' > "${backup_dir}/status" || return 1
    chmod 0600 "${backup_dir}/status" || return 1
    service_stopped=1
    "$CROWDSEC_SYSTEMCTL" stop crowdsec || return "$EX_TEMPFAIL"
    cp -a "$CROWDSEC_CONFIG_DIR" "${backup_dir}/config" || return 1
    cp -a "$CROWDSEC_DATA_DIR" "${backup_dir}/data" || return 1
    export CROWDSEC_RULES_OWNER_PID="$BASHPID"
    mutation_started=1
    if (( index_changed != 0 )); then
        cp -p -- "$new_index" "$index_path" || return 1
        CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 _crowdsec_run_cscli hub upgrade \
            || return "$EX_TEMPFAIL"
    fi
    _crowdsec_reconcile_required_hub_content || return "$EX_TEMPFAIL"
    _crowdsec_validate_required_hub_content || return "$EX_TEMPFAIL"
    "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
        || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" start crowdsec || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_TEMPFAIL"
    _crowdsec_run_cscli lapi status >/dev/null || return "$EX_TEMPFAIL"
    printf 'completed\n' > "${backup_dir}/status" || return 1
    chmod 0600 "${backup_dir}/status" || return 1
    committed=1
    service_stopped=0
    state_result=updated
    printf 'CrowdSec rules updated.\nBackup: %s\n' "$backup_dir"
)

_crowdsec_restore_repair() {
    local backup_dir="$1"
    if "$CROWDSEC_SYSTEMCTL" stop crowdsec \
            && rm -rf -- "$CROWDSEC_CONFIG_DIR" "$CROWDSEC_DATA_DIR" \
            && cp -a "${backup_dir}/config" "$CROWDSEC_CONFIG_DIR" \
            && cp -a "${backup_dir}/data" "$CROWDSEC_DATA_DIR" \
            && cp -p "${backup_dir}/crowdsec.service" "$CROWDSEC_SERVICE_FILE" \
            && "$CROWDSEC_SYSTEMCTL" daemon-reload \
            && "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
            && "$CROWDSEC_SYSTEMCTL" start crowdsec \
            && "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec \
            && _crowdsec_run_cscli lapi status >/dev/null; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        printf 'CrowdSec repair failed and was rolled back. Backup: %s\n' \
            "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'CrowdSec repair failed; rollback health verification also failed. Backup: %s\n' \
        "$backup_dir" >&2
    return 1
}

crowdsec_repair() (
    local parser='crowdsecurity/syslog-logs' role
    local candidate='' backup_dir='' parser_current=0 service_current=0
    local service_stopped=0 mutation_started=0 committed=0

    # shellcheck disable=SC2329  # Invoked indirectly by the EXIT trap.
    _crowdsec_repair_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        [[ -z "$candidate" ]] || rm -f -- "$candidate"
        if (( mutation_started != 0 && committed == 0 )); then
            _crowdsec_restore_repair "$backup_dir" || exit_code=$EX_TEMPFAIL
        elif (( service_stopped != 0 && committed == 0 )); then
            if "$CROWDSEC_SYSTEMCTL" start crowdsec \
                    && "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec; then
                printf 'failed\n' > "${backup_dir}/status"
            else
                printf 'rollback-failed\n' > "${backup_dir}/status"
                exit_code=$EX_TEMPFAIL
            fi
            chmod 0600 "${backup_dir}/status"
        fi
        exit "$exit_code"
    }
    trap _crowdsec_repair_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    [[ -x "$CSCLI_BIN" && -x "$CROWDSEC_BIN" \
        && -f "${CROWDSEC_CONFIG_DIR}/config.yaml" \
        && -d "${CROWDSEC_CONFIG_DIR}/hub" \
        && ! -L "$CROWDSEC_CONFIG_DIR" \
        && ! -L "${CROWDSEC_CONFIG_DIR}/hub" \
        && -d "$CROWDSEC_DATA_DIR" \
        && ! -L "$CROWDSEC_DATA_DIR" \
        && -f "$CROWDSEC_SERVICE_FILE" \
        && ! -L "$CROWDSEC_SERVICE_FILE" \
        && -f "$CROWDSEC_ROLE_FILE" \
        && ! -L "$CROWDSEC_ROLE_FILE" ]] || return "$EX_UNAVAILABLE"
    IFS= read -r role < "$CROWDSEC_ROLE_FILE"
    crowdsec_validate_role "$role" >/dev/null 2>&1 || {
        printf 'CrowdSec managed role state is invalid.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
        || return "$EX_UNAVAILABLE"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_UNAVAILABLE"
    _crowdsec_run_cscli lapi status >/dev/null || return "$EX_UNAVAILABLE"
    if ! _crowdsec_validate_required_hub_content >/dev/null 2>&1; then
        crowdsec_rules_update || return $?
    fi

    # Taken after the nested rule update (which holds the same lock itself) and
    # held through commit or rollback, so a Central API change cannot be
    # overwritten by this transaction's older backup.
    _crowdsec_config_lock \
        'A CrowdSec rule update or Central API change is already running.' \
        || return $?
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_UNAVAILABLE"
    _crowdsec_run_cscli lapi status >/dev/null || return "$EX_UNAVAILABLE"

    candidate=$(mktemp "${CROWDSEC_SERVICE_FILE}.repair.XXXXXX") || return 1
    _crowdsec_render_service "$candidate" || return 1
    chmod 0644 "$candidate" || return 1
    cmp -s "$candidate" "$CROWDSEC_SERVICE_FILE" && service_current=1
    if _crowdsec_run_cscli parsers inspect "$parser" >/dev/null 2>&1; then
        parser_current=1
    fi
    if (( service_current != 0 && parser_current != 0 )); then
        printf 'CrowdSec repair: no migration required.\n'
        return 0
    fi

    install -d -m 0700 "$CROWDSEC_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d "${CROWDSEC_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-crowdsec-repair-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir" || return 1
    printf 'pending\n' > "${backup_dir}/status" || return 1
    chmod 0600 "${backup_dir}/status" || return 1
    service_stopped=1
    "$CROWDSEC_SYSTEMCTL" stop crowdsec || return "$EX_TEMPFAIL"
    cp -a "$CROWDSEC_CONFIG_DIR" "${backup_dir}/config" || return 1
    cp -a "$CROWDSEC_DATA_DIR" "${backup_dir}/data" || return 1
    cp -p "$CROWDSEC_SERVICE_FILE" "${backup_dir}/crowdsec.service" || return 1
    mutation_started=1

    if (( service_current == 0 )); then
        mv -- "$candidate" "$CROWDSEC_SERVICE_FILE" || return 1
        candidate=''
    fi
    if (( parser_current == 0 )); then
        CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 _crowdsec_run_cscli hub update \
            || return "$EX_TEMPFAIL"
        CROWDSEC_CSCLI_TIMEOUT_SECONDS=600 _crowdsec_run_cscli parsers install "$parser" \
            || return "$EX_TEMPFAIL"
    fi
    _crowdsec_run_cscli parsers inspect "$parser" >/dev/null 2>&1 \
        || return "$EX_TEMPFAIL"
    "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
        || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" daemon-reload || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" start crowdsec || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_TEMPFAIL"
    _crowdsec_run_cscli lapi status >/dev/null || return "$EX_TEMPFAIL"
    printf 'completed\n' > "${backup_dir}/status" || return 1
    chmod 0600 "${backup_dir}/status" || return 1
    committed=1
    service_stopped=0
    printf 'CrowdSec service and log parser repaired.\nBackup: %s\n' "$backup_dir"
)

_crowdsec_rules_schedule_preflight() {
    local role
    [[ -f "$CROWDSEC_ROLE_FILE" && ! -L "$CROWDSEC_ROLE_FILE" \
        && -f "${cur_dir}/conf/crowdsec/lnmp-crowdsec-rules-update.service" \
        && -f "${cur_dir}/conf/crowdsec/lnmp-crowdsec-rules-update.timer" ]] \
        || return "$EX_UNAVAILABLE"
    IFS= read -r role < "$CROWDSEC_ROLE_FILE"
    crowdsec_validate_role "$role" >/dev/null 2>&1 || return "$EX_UNAVAILABLE"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_UNAVAILABLE"
}

crowdsec_rules_schedule_enable() (
    local committed=0 file had_service=0 had_timer=0 mutation_started=0
    local previous_active=0 previous_enabled=0 work_dir=''

    # shellcheck disable=SC2329  # Invoked indirectly by the EXIT trap.
    _crowdsec_schedule_enable_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        if (( mutation_started != 0 && committed == 0 )); then
            local rollback_failed=0
            "$CROWDSEC_SYSTEMCTL" disable --now lnmp-crowdsec-rules-update.timer \
                >/dev/null 2>&1 || true
            if (( had_service != 0 )); then
                cp -p -- "${work_dir}/service" "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" \
                    || rollback_failed=1
            else
                rm -f -- "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" || rollback_failed=1
            fi
            if (( had_timer != 0 )); then
                cp -p -- "${work_dir}/timer" "$CROWDSEC_RULES_UPDATE_TIMER_FILE" \
                    || rollback_failed=1
            else
                rm -f -- "$CROWDSEC_RULES_UPDATE_TIMER_FILE" || rollback_failed=1
            fi
            "$CROWDSEC_SYSTEMCTL" daemon-reload || rollback_failed=1
            if (( previous_enabled != 0 )); then
                "$CROWDSEC_SYSTEMCTL" enable lnmp-crowdsec-rules-update.timer \
                    >/dev/null || rollback_failed=1
            fi
            if (( previous_active != 0 )); then
                "$CROWDSEC_SYSTEMCTL" start lnmp-crowdsec-rules-update.timer \
                    || rollback_failed=1
            fi
            if (( rollback_failed != 0 )); then
                printf 'CrowdSec rule schedule rollback failed.\n' >&2
                exit_code=$EX_TEMPFAIL
            fi
        fi
        [[ -z "$work_dir" ]] || rm -rf -- "$work_dir"
        exit "$exit_code"
    }
    trap _crowdsec_schedule_enable_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM


    _crowdsec_rules_schedule_preflight || return $?
    for file in "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" "$CROWDSEC_RULES_UPDATE_TIMER_FILE"; do
        [[ ! -e "$file" || -f "$file" && ! -L "$file" ]] || return "$EX_UNAVAILABLE"
        if [[ -f "$file" ]] && ! grep -Fqx '# Managed by lnmp-stack.' "$file"; then
            printf 'Refusing to replace an unmanaged systemd unit: %s\n' "$file" >&2
            return "$EX_USAGE"
        fi
    done
    work_dir=$(mktemp -d) || return 1
    chmod 0700 "$work_dir" || return 1
    if [[ -f "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" ]]; then
        cp -p -- "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" "${work_dir}/service" || return 1
        had_service=1
    fi
    if [[ -f "$CROWDSEC_RULES_UPDATE_TIMER_FILE" ]]; then
        cp -p -- "$CROWDSEC_RULES_UPDATE_TIMER_FILE" "${work_dir}/timer" || return 1
        had_timer=1
    fi
    "$CROWDSEC_SYSTEMCTL" is-enabled --quiet lnmp-crowdsec-rules-update.timer \
        && previous_enabled=1
    "$CROWDSEC_SYSTEMCTL" is-active --quiet lnmp-crowdsec-rules-update.timer \
        && previous_active=1

    mutation_started=1
    install -m 0644 "${cur_dir}/conf/crowdsec/lnmp-crowdsec-rules-update.service" \
        "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" || return 1
    install -m 0644 "${cur_dir}/conf/crowdsec/lnmp-crowdsec-rules-update.timer" \
        "$CROWDSEC_RULES_UPDATE_TIMER_FILE" || return 1
    "$CROWDSEC_SYSTEMCTL" daemon-reload || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" enable --now lnmp-crowdsec-rules-update.timer \
        || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" is-enabled --quiet lnmp-crowdsec-rules-update.timer \
        || return "$EX_TEMPFAIL"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet lnmp-crowdsec-rules-update.timer \
        || return "$EX_TEMPFAIL"
    committed=1
    printf 'Daily CrowdSec Hub updates enabled with a randomized delay of up to 6 hours.\n'
)

crowdsec_rules_schedule_disable() {
    [[ -f "$CROWDSEC_RULES_UPDATE_TIMER_FILE" \
        && ! -L "$CROWDSEC_RULES_UPDATE_TIMER_FILE" ]] || return "$EX_UNAVAILABLE"
    "$CROWDSEC_SYSTEMCTL" disable --now lnmp-crowdsec-rules-update.timer \
        || return "$EX_TEMPFAIL"
    if "$CROWDSEC_SYSTEMCTL" is-enabled --quiet lnmp-crowdsec-rules-update.timer \
            || "$CROWDSEC_SYSTEMCTL" is-active --quiet lnmp-crowdsec-rules-update.timer; then
        return "$EX_TEMPFAIL"
    fi
    printf 'Automatic CrowdSec Hub updates disabled.\n'
}

crowdsec_rules_schedule_status() {
    local field role=uninstalled state_value value
    [[ -r "$CROWDSEC_ROLE_FILE" ]] && IFS= read -r role < "$CROWDSEC_ROLE_FILE"
    printf 'Role: %s\n' "$role"
    if [[ -f "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" \
            && -f "$CROWDSEC_RULES_UPDATE_TIMER_FILE" \
            && ! -L "$CROWDSEC_RULES_UPDATE_SERVICE_FILE" \
            && ! -L "$CROWDSEC_RULES_UPDATE_TIMER_FILE" ]]; then
        printf 'Schedule units: installed\n'
    else
        printf 'Schedule units: not installed\n'
    fi
    value=$("$CROWDSEC_SYSTEMCTL" is-enabled lnmp-crowdsec-rules-update.timer 2>/dev/null \
        || true)
    printf 'Timer enabled: %s\n' "${value:-unavailable}"
    value=$("$CROWDSEC_SYSTEMCTL" is-active lnmp-crowdsec-rules-update.timer 2>/dev/null \
        || true)
    printf 'Timer active: %s\n' "${value:-unavailable}"
    value=$("$CROWDSEC_SYSTEMCTL" show lnmp-crowdsec-rules-update.timer \
        --property=NextElapseUSecRealtime --value 2>/dev/null || true)
    printf 'Next run: %s\n' "${value:-unavailable}"
    for field in result last_attempt last_success backup hub_index_sha256; do
        state_value=$(_crowdsec_rules_state_value "$field" 2>/dev/null || true)
        printf '%s: %s\n' "$field" "${state_value:-unavailable}"
    done
}


crowdsec_allow_add() {
    local role=uninstalled
    [[ -r "$CROWDSEC_ROLE_FILE" ]] && role=$(cat "$CROWDSEC_ROLE_FILE")
    if [[ "$role" = node ]]; then
        printf 'Allowlists are managed on the CrowdSec controller; run this command there.\n' >&2
        return "$EX_USAGE"
    fi
    local value="$1"
    python3 - "$value" <<'PY' >/dev/null 2>&1 || {
import ipaddress, sys
ipaddress.ip_network(sys.argv[1], strict=False)
PY
        printf 'Invalid IP address or CIDR: %s\n' "$value" >&2
        return "$EX_USAGE"
    }
    _crowdsec_run_cscli allowlists inspect lnmp-good-actors >/dev/null 2>&1 \
        || _crowdsec_run_cscli allowlists create lnmp-good-actors -d 'LNMP operator allowlist' || return 1
    _crowdsec_run_cscli allowlists add lnmp-good-actors "$value"
}

# Print config.yaml with its managed online_client block carrying explicit
# pull/sharing values. Fails (exit 3) when the credentials_path anchor is absent.
_crowdsec_render_online_client() {
    local config_file="$1" community="$2" blocklists="$3" sharing="$4"
    awk -v community="$community" -v blocklists="$blocklists" -v sharing="$sharing" '
        function flag(value) { return value == "on" ? "true" : "false" }
        /^    online_client:[[:space:]]*$/ { inblock = 1; print; next }
        inblock && /^      / {
            if ($0 ~ /^      pull:[[:space:]]*$/) { skip = 1; next }
            if ($0 ~ /^      sharing:/) { next }
            if (skip && $0 ~ /^        /) { next }
            skip = 0
            print
            if ($0 ~ /^      credentials_path:/) {
                print "      pull:"
                print "        community: " flag(community)
                print "        blocklists: " flag(blocklists)
                print "      sharing: " flag(sharing)
                emitted = 1
            }
            next
        }
        { inblock = 0; skip = 0; print }
        END { exit emitted ? 0 : 3 }
    ' "$config_file"
}

# on/off for an explicit online_client key; default(on) when unset, because
# upstream enables pull and sharing for any registered engine.
_crowdsec_online_setting() {
    local key="$1" value
    [[ -r "${CROWDSEC_CONFIG_DIR}/config.yaml" ]] || { printf 'unknown\n'; return 0; }
    value=$(awk -v key="$key" '
        /^    online_client:[[:space:]]*$/ { inblock = 1; next }
        inblock && !/^      / { inblock = 0 }
        inblock && key == "sharing" && /^      sharing:/ { print $2; exit }
        inblock && key != "sharing" && $0 ~ ("^        " key ":") { print $2; exit }
    ' "${CROWDSEC_CONFIG_DIR}/config.yaml") || value=unknown
    case "$value" in
        true) printf 'on\n' ;;
        false) printf 'off\n' ;;
        '') printf 'default(on)\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

_crowdsec_console_setting() {
    local key="$1" value
    [[ -r "${CROWDSEC_CONFIG_DIR}/console.yaml" ]] || { printf 'unknown\n'; return 0; }
    value=$(awk -v key="$key" '$1 == key ":" { print $2; exit }' \
        "${CROWDSEC_CONFIG_DIR}/console.yaml") || value=unknown
    case "$value" in
        true) printf 'on\n' ;;
        false) printf 'off\n' ;;
        '') printf 'default\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

_crowdsec_capi_registered() {
    local file="${CROWDSEC_CONFIG_DIR}/online_api_credentials.yaml"
    [[ -s "$file" && ! -L "$file" ]] \
        && grep -q '^login:' "$file" \
        && grep -q '^password:' "$file" \
        && grep -q '^url:' "$file"
}

# yes, no, or unknown. The managed files are root-only, so an unprivileged
# reader must not be told "no" about credentials it cannot open.
_crowdsec_capi_registration_state() {
    local file="${CROWDSEC_CONFIG_DIR}/online_api_credentials.yaml"
    if [[ -e "$file" && ! -r "$file" ]]; then
        printf 'unknown\n'
    elif _crowdsec_capi_registered; then
        printf 'yes\n'
    else
        printf 'no\n'
    fi
}

# Central API decisions and shared signals are keyed on the address Nginx sees.
# Behind a proxy without restored client addresses, pulled IPs never match real
# visitors and shared signals name the proxy instead of the attacker. The host
# cannot tell whether it sits behind a proxy, so the operator must say which
# case applies. Exit 64: the declaration is missing or contradictory; exit 69:
# real-IP restoration is configured but not healthy.
_crowdsec_require_edge_identity() {
    local direct_origin="$1"
    if [[ -e "$CLOUDFLARE_REAL_IP_FILE" || -L "$CLOUDFLARE_REAL_IP_FILE" ]]; then
        if [[ "$direct_origin" = 1 ]]; then
            printf '%s\n' \
                '--direct-origin contradicts the Cloudflare real-IP configuration on this host.' \
                'Remove --direct-origin, or remove the real-IP file if no proxy fronts this host.' >&2
            return "$EX_USAGE"
        fi
        cloudflare_real_ip_inspect >/dev/null 2>&1 || {
            printf '%s\n' \
                'Cloudflare real-IP configuration is present but failed inspection.' \
                'Run "lnmp cloudflare real-ip inspect", then "lnmp --yes cloudflare real-ip update".' >&2
            return "$EX_UNAVAILABLE"
        }
        printf 'Edge identity: Cloudflare real-IP verified.\n'
        return 0
    fi
    if [[ "$direct_origin" != 1 ]]; then
        printf '%s\n' \
            'No trusted-edge real-IP configuration was found.' \
            'If this host is behind Cloudflare, run "lnmp --yes cloudflare real-ip update" first.' \
            'If clients connect directly to this host, rerun with --direct-origin.' >&2
        return "$EX_USAGE"
    fi
    printf 'Edge identity: direct origin declared by the operator.\n'
}

_crowdsec_capi_restore() {
    local backup_dir="$1" file
    for file in config.yaml console.yaml online_api_credentials.yaml; do
        cat -- "${backup_dir}/${file}" > "${CROWDSEC_CONFIG_DIR}/${file}" || return 1
        chmod 0600 "${CROWDSEC_CONFIG_DIR}/${file}" || return 1
    done
    "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error \
        && "$CROWDSEC_SYSTEMCTL" restart crowdsec \
        && "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec \
        && _crowdsec_run_cscli lapi status >/dev/null
}

# _crowdsec_capi_apply enable|disable SHARING COMMUNITY BLOCKLISTS
# One transaction for Central API registration and explicit sharing/pull
# settings. Registration writes to a private temporary file first; a failure
# after the live files change restores all three from a root-only backup, so no
# credentials survive a rolled-back run. The remote machine entry cannot be
# deleted by the client.
_crowdsec_capi_apply() (
    local mode="$1" sharing="$2" community="$3" blocklists="$4" direct_origin="${5:-0}"
    local config_file="${CROWDSEC_CONFIG_DIR}/config.yaml"
    local console_file="${CROWDSEC_CONFIG_DIR}/console.yaml"
    local cred_file="${CROWDSEC_CONFIG_DIR}/online_api_credentials.yaml"
    local role='' backup_dir='' work_dir='' file
    local was_registered=0 mutation_started=0 committed=0 purge_rc=0 already_disabled=0

    # shellcheck disable=SC2329  # Invoked indirectly by the EXIT trap.
    _crowdsec_capi_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        if (( mutation_started == 0 && committed == 0 )) && [[ -n "$backup_dir" ]]; then
            rm -rf -- "$backup_dir"
        fi
        if (( mutation_started != 0 && committed == 0 )); then
            if _crowdsec_capi_restore "$backup_dir"; then
                printf 'rolled-back\n' > "${backup_dir}/status"
                printf 'CrowdSec Central API change failed and was rolled back. Backup: %s\n' \
                    "$backup_dir" >&2
            else
                printf 'rollback-failed\n' > "${backup_dir}/status"
                printf 'CrowdSec Central API rollback failed. Backup: %s\n' "$backup_dir" >&2
                exit_code=$EX_TEMPFAIL
            fi
            chmod 0600 "${backup_dir}/status"
        fi
        [[ -z "$work_dir" ]] || rm -rf -- "$work_dir"
        exit "$exit_code"
    }
    trap _crowdsec_capi_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    [[ -x "$CSCLI_BIN" && -x "$CROWDSEC_BIN" \
        && ! -L "$CROWDSEC_CONFIG_DIR" \
        && -f "$config_file" && ! -L "$config_file" \
        && -f "$console_file" && ! -L "$console_file" \
        && -f "$cred_file" && ! -L "$cred_file" \
        && -f "$CROWDSEC_ROLE_FILE" && ! -L "$CROWDSEC_ROLE_FILE" ]] \
        || return "$EX_UNAVAILABLE"
    IFS= read -r role < "$CROWDSEC_ROLE_FILE"
    crowdsec_validate_role "$role" >/dev/null 2>&1 || {
        printf 'CrowdSec managed role state is invalid.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    if [[ "$role" = node ]]; then
        printf 'The Central API is configured on standalone or controller hosts only; nodes consume controller decisions.\n' >&2
        return "$EX_USAGE"
    fi
    # Checked before the lock, backup, or registration so a refusal leaves no trace.
    if [[ "$mode" = enable ]]; then
        _crowdsec_require_edge_identity "$direct_origin" || return $?
    fi
    grep -q '^    online_client:[[:space:]]*$' "$config_file" || {
        printf 'CrowdSec config.yaml has no managed online_client block.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    # Shared with rule update and repair: all three rewrite the config tree.
    _crowdsec_config_lock \
        'A CrowdSec rule update, repair, or Central API change is already running.' \
        || return $?
    "$CROWDSEC_BIN" -c "$config_file" -t -error || return "$EX_UNAVAILABLE"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_UNAVAILABLE"
    _crowdsec_run_cscli lapi status >/dev/null || return "$EX_UNAVAILABLE"

    if _crowdsec_capi_registered; then was_registered=1; fi
    if [[ "$mode" = disable ]] && (( was_registered == 0 )) \
            && [[ "$(_crowdsec_online_setting sharing)" = off \
                && "$(_crowdsec_online_setting community)" = off \
                && "$(_crowdsec_online_setting blocklists)" = off ]]; then
        already_disabled=1
    fi

    if (( already_disabled == 0 )); then
        work_dir=$(mktemp -d) || return 1
        chmod 0700 "$work_dir" || return 1
    fi
    if (( already_disabled == 0 )) && [[ "$mode" = enable ]] && (( was_registered == 0 )); then
        _crowdsec_run_cscli capi register -f "${work_dir}/credentials.yaml" >/dev/null \
            || return "$EX_TEMPFAIL"
        if ! { [[ -s "${work_dir}/credentials.yaml" ]] \
                && grep -q '^login:' "${work_dir}/credentials.yaml" \
                && grep -q '^password:' "${work_dir}/credentials.yaml" \
                && grep -q '^url:' "${work_dir}/credentials.yaml"; }; then
            printf 'Central API registration returned unusable credentials.\n' >&2
            return "$EX_TEMPFAIL"
        fi
    fi
    if (( already_disabled == 0 )); then
        _crowdsec_render_online_client "$config_file" "$community" "$blocklists" "$sharing" \
            > "${work_dir}/config.yaml" || return "$EX_UNAVAILABLE"
        _crowdsec_render_console "${work_dir}/console.yaml" || return 1

        # The backup exists only once every candidate is ready; the exit trap
        # removes it again if the run ends before any live file changes.
        install -d -m 0700 "$CROWDSEC_BACKUP_ROOT" || return 1
        backup_dir=$(mktemp -d "${CROWDSEC_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-crowdsec-capi-XXXXXX") \
            || return 1
        chmod 0700 "$backup_dir" || return 1
        printf 'pending\n' > "${backup_dir}/status" || return 1
        chmod 0600 "${backup_dir}/status" || return 1
        for file in config.yaml console.yaml online_api_credentials.yaml; do
            cp -p -- "${CROWDSEC_CONFIG_DIR}/${file}" "${backup_dir}/${file}" || return 1
        done

        mutation_started=1
        cat -- "${work_dir}/config.yaml" > "$config_file" || return 1
        cat -- "${work_dir}/console.yaml" > "$console_file" || return 1
        if [[ "$mode" = disable ]]; then
            : > "$cred_file" || return 1
        elif [[ -s "${work_dir}/credentials.yaml" ]]; then
            cat -- "${work_dir}/credentials.yaml" > "$cred_file" || return 1
        fi
        chmod 0600 "$config_file" "$console_file" "$cred_file" || return 1
        "$CROWDSEC_BIN" -c "$config_file" -t -error || return "$EX_TEMPFAIL"
        "$CROWDSEC_SYSTEMCTL" restart crowdsec || return "$EX_TEMPFAIL"
        "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_TEMPFAIL"
        _crowdsec_run_cscli lapi status >/dev/null || return "$EX_TEMPFAIL"
        if [[ "$mode" = enable ]]; then
            _crowdsec_run_cscli capi status >/dev/null || return "$EX_TEMPFAIL"
        fi
        printf 'completed\n' > "${backup_dir}/status" || return 1
        chmod 0600 "${backup_dir}/status" || return 1
    fi
    committed=1

    # Already-pulled decisions stay enforced until they expire. Remove the
    # origins whose pull is off. `disable` always attempts both, including on
    # an already-disabled host, so a purge that failed after the settings
    # committed is repaired by simply rerunning the command.
    if (( was_registered != 0 )) || [[ "$mode" = disable ]]; then
        if [[ "$community" = off ]]; then
            _crowdsec_run_cscli decisions delete --origin CAPI >/dev/null || purge_rc=$EX_TEMPFAIL
        fi
        if [[ "$blocklists" = off ]]; then
            _crowdsec_run_cscli decisions delete --origin lists >/dev/null || purge_rc=$EX_TEMPFAIL
        fi
    fi
    if (( already_disabled != 0 )); then
        if (( purge_rc != 0 )); then
            printf 'Removing previously pulled decisions failed; rerun this command.\n' >&2
            return "$purge_rc"
        fi
        printf 'CrowdSec Central API is already disabled; pulled decisions were cleared.\n'
        return 0
    fi
    printf 'CrowdSec Central API %sd: sharing=%s pull-community=%s pull-blocklists=%s.\n' \
        "$mode" "$sharing" "$community" "$blocklists"
    printf 'Backup: %s\n' "$backup_dir"
    if [[ "$mode" = enable ]]; then
        printf 'The remote machine registration cannot be deleted by this tool.\n'
        printf 'Community decisions arrive after the first Central API pull, not immediately.\n'
        if [[ "$sharing" = on ]]; then
            printf 'Sharing sends scenario name/hash, timestamp, machine ID, source IP and geolocation.\n'
            printf 'Confirm Nginx logs real client IPs (behind Cloudflare: lnmp cloudflare real-ip update).\n'
        else
            printf 'Without sharing, CrowdSec provides at most the Lite community list.\n'
        fi
    else
        printf 'Credentials were removed from the active configuration; the backup retains them.\n'
    fi
    if (( purge_rc != 0 )); then
        printf 'Settings applied, but removing previously pulled decisions failed; rerun this command.\n' >&2
        return "$purge_rc"
    fi
)

crowdsec_capi_enable() {
    local sharing="$1" community="$2" blocklists="$3" direct_origin="${4:-0}"
    if [[ "$sharing" = off && "$community" = off && "$blocklists" = off ]]; then
        printf 'Every Central API setting is off; use "lnmp crowdsec capi disable".\n' >&2
        return "$EX_USAGE"
    fi
    _crowdsec_capi_apply enable "$sharing" "$community" "$blocklists" "$direct_origin"
}

crowdsec_capi_disable() {
    _crowdsec_capi_apply disable off off off
}

# Active decisions grouped by origin and scope, one "origin scope count" line
# per group; fails when the local API cannot be queried. Each origin is queried
# on its own: cscli deduplicates a listing on type, scope, and value without
# the origin, so one combined listing would hide a local decision for an
# address that the Central API also bans. `--all` removes the default 100-alert
# limit; `--origin` also admits Central API decisions, which cscli otherwise
# omits.
_crowdsec_decision_counts() {
    local origin json
    for origin in cscli crowdsec console cscli-import lists CAPI remediation_sync; do
        json=$(_crowdsec_run_cscli decisions list --all --origin "$origin" -o json 2>/dev/null) \
            || return 1
        python3 -c '
import collections, json, sys
origin = sys.argv[1]
counts = collections.Counter()
for alert in json.load(sys.stdin) or []:
    for decision in alert.get("decisions") or []:
        counts[decision.get("scope") or "unknown"] += 1
for scope, total in sorted(counts.items()):
    print(origin, scope, total)
' "$origin" <<< "$json" || return 1
    done
}

# Operator allowlist values, one per line. Returns 2 when the allowlist does not
# exist and 1 when the local API cannot answer, so an outage is never reported
# as a missing list.
_crowdsec_allowlist_values() {
    local listing raw
    listing=$(_crowdsec_run_cscli allowlists list -o raw 2>/dev/null) || return 1
    python3 -c '
import csv, sys
names = {row.get("name") for row in csv.DictReader(sys.stdin)}
sys.exit(0 if "lnmp-good-actors" in names else 2)
' <<< "$listing" || return $?
    raw=$(_crowdsec_run_cscli allowlists inspect lnmp-good-actors -o raw 2>/dev/null) || return 1
    python3 -c '
import csv, sys
for row in csv.DictReader(sys.stdin):
    if row.get("value"):
        print(row["value"])
' <<< "$raw"
}

_crowdsec_capi_observability() {
    local counts origin scope total line values rc shown=0
    printf 'Active decisions by origin:\n'
    if counts=$(_crowdsec_decision_counts); then
        if [[ -z "$counts" ]]; then
            printf '  none\n'
        else
            while read -r origin scope total; do
                printf '  %s %s: %s\n' "$origin" "$scope" "$total"
            done <<< "$counts"
        fi
    else
        printf '  unavailable (local API not reachable or managed files are root-only)\n'
    fi
    printf 'Operator allowlist (lnmp-good-actors):\n'
    rc=0
    values=$(_crowdsec_allowlist_values) || rc=$?
    if (( rc == 2 )); then
        printf '  not created; add known callbacks with "lnmp --yes crowdsec allow add"\n'
    elif (( rc != 0 )); then
        printf '  unavailable (local API not reachable or managed files are root-only)\n'
    elif [[ -z "$values" ]]; then
        printf '  empty\n'
    else
        while IFS= read -r line; do
            (( shown < 20 )) || break
            printf '  %s\n' "$line"
            shown=$((shown + 1))
        done <<< "$values"
        total=$(wc -l <<< "$values" | tr -d ' ')
        (( total <= 20 )) || printf '  ... and %s more\n' "$((total - 20))"
    fi
}

# crowdsec_capi_status [remote]: local state only unless remote=1, because
# `cscli capi status` authenticates against the rate-limited Central API.
crowdsec_capi_status() {
    local remote="${1:-0}" role=uninstalled registered
    [[ -r "$CROWDSEC_ROLE_FILE" ]] && IFS= read -r role < "$CROWDSEC_ROLE_FILE"
    registered=$(_crowdsec_capi_registration_state)
    printf 'Role: %s\n' "$role"
    printf 'Central API registered: %s\n' "$registered"
    printf 'Sharing signals: %s\n' "$(_crowdsec_online_setting sharing)"
    printf 'Pull community blocklist: %s\n' "$(_crowdsec_online_setting community)"
    printf 'Pull console blocklists: %s\n' "$(_crowdsec_online_setting blocklists)"
    printf 'Share custom scenarios: %s\n' "$(_crowdsec_console_setting share_custom)"
    printf 'Share tainted scenarios: %s\n' "$(_crowdsec_console_setting share_tainted)"
    if [[ -e "$CLOUDFLARE_REAL_IP_FILE" || -L "$CLOUDFLARE_REAL_IP_FILE" ]]; then
        printf 'Edge identity: Cloudflare real-IP configured (verify with "lnmp cloudflare real-ip inspect")\n'
    else
        printf 'Edge identity: no trusted-edge real-IP configuration (direct origin assumed)\n'
    fi
    if [[ "$registered" != no ]]; then
        _crowdsec_capi_observability
    fi
    if [[ "$remote" = 1 ]]; then
        if [[ "$registered" = unknown ]]; then
            printf 'Managed CrowdSec files are root-only; rerun as root.\n' >&2
            return "$EX_UNAVAILABLE"
        fi
        if [[ "$registered" != yes ]]; then
            printf 'Not registered; no Central API contact is configured.\n'
            return 0
        fi
        printf 'Contacting the Central API (rate limited; do not poll):\n'
        _crowdsec_run_cscli capi status || return "$EX_TEMPFAIL"
    fi
}

crowdsec_status() {
    local role=uninstalled
    [[ -r "$CROWDSEC_ROLE_FILE" ]] && role=$(cat "$CROWDSEC_ROLE_FILE")
    printf 'Role: %s\n' "$role"
    case "$(_crowdsec_capi_registration_state)" in
        yes)
            printf 'Central API: registered (sharing=%s pull-community=%s pull-blocklists=%s)\n' \
                "$(_crowdsec_online_setting sharing)" "$(_crowdsec_online_setting community)" \
                "$(_crowdsec_online_setting blocklists)"
            ;;
        unknown) printf 'Central API: unknown (managed files are root-only)\n' ;;
        *) printf 'Central API: not registered\n' ;;
    esac
    printf 'Engine: '
    "$CROWDSEC_BIN" -version 2>/dev/null | head -n 1 || printf 'unavailable\n'
    printf 'CrowdSec service: '
    "$CROWDSEC_SYSTEMCTL" is-active crowdsec 2>/dev/null || true
    printf 'Nginx service: '
    "$CROWDSEC_SYSTEMCTL" is-active nginx 2>/dev/null || true
}

crowdsec_inspect() {
    "$CROWDSEC_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" -t -error || return 1
    "$CROWDSEC_NGINX_BIN" -t || return 1
    "$CROWDSEC_SYSTEMCTL" is-active --quiet crowdsec || return "$EX_UNAVAILABLE"
    "$CROWDSEC_SYSTEMCTL" is-active --quiet nginx || return "$EX_UNAVAILABLE"
    timeout --signal=TERM --kill-after=2s 10s \
        "$CSCLI_BIN" -c "${CROWDSEC_CONFIG_DIR}/config.yaml" lapi status </dev/null
}
