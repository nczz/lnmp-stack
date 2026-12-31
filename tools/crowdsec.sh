#!/usr/bin/env bash
# tools/crowdsec.sh — CrowdSec security-engine and Nginx remediation management.
set -euo pipefail

LNMP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "${LNMP_DIR}/versions.conf"
source "${LNMP_DIR}/lnmp.conf"
# shellcheck source=/dev/null
[[ -f "${LNMP_DIR}/lnmp.conf.local" ]] && source "${LNMP_DIR}/lnmp.conf.local"
# shellcheck source=/dev/null
source "${LNMP_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${LNMP_DIR}/lib/vhost_security.sh"
# shellcheck source=/dev/null
source "${LNMP_DIR}/lib/cloudflare.sh"
# shellcheck source=/dev/null
source "${LNMP_DIR}/lib/crowdsec.sh"

show_usage() {
    cat <<'EOF'
Usage:
  lnmp crowdsec install [options]
  lnmp crowdsec {status|inspect}
  lnmp --yes crowdsec repair
  lnmp --yes crowdsec rules update
  lnmp crowdsec rules schedule {enable|status|disable}
  lnmp crowdsec allow add <IP-or-CIDR>
  lnmp --yes crowdsec capi enable [--sharing on|off] [--pull-community on|off]
                                  [--pull-blocklists on|off] [--direct-origin]
  lnmp --yes crowdsec capi disable
  lnmp crowdsec capi status [--remote]

Install options:
  --role standalone|controller|node   Default: standalone.
  --listen IP:port                    LAPI listener for standalone/controller;
                                      standalone defaults to 127.0.0.1:8080;
                                      controller requires a non-loopback private IP.
  --controller-node IP-or-CIDR        Required/repeatable for controller; UFW
                                      permits only these sources to reach LAPI.
  --lapi-url http(s)://IP:port        Required for node; IP literals only.
  --machine-credentials /private/file Required for node; copied, never printed.
  --bouncer-key-file /private/file    Required for node; optional for local LAPI.

Central API (CAPI), off by default and never changed by install or repair:
  enable      Registers an anonymous machine with api.crowdsec.net (no account)
              and writes explicit settings. Standalone/controller only.
              --sharing           Send alert metadata (scenario name/hash, time,
                                  machine ID, source IP, geolocation). Default: off.
              --pull-community    Pull the Community Blocklist. Default: on.
                                  Without --sharing, CrowdSec supplies at most the
                                  Lite list.
              --pull-blocklists   Pull console-subscribed blocklists. Default: off.
  disable     Empties the credentials and turns all three settings off; pulled
              CAPI/list decisions are removed. The remote registration remains.
  status      Local settings; --remote also authenticates to the Central API
              (rate limited; do not poll).
Custom, tainted, manual, and context console sharing are always off.

Roles:
  standalone  Local log processor, LAPI, AppSec, and Nginx remediation.
  controller  Same components with an explicitly reachable LAPI listener for
              shared decisions across hosts.
  node        Local log processor/AppSec/Nginx using a controller's LAPI.

The pinned Nginx bouncer requires an existing Lua-enabled Nginx build. Install
never recompiles Nginx or changes an existing CrowdSec deployment implicitly.
Credential files must be operator-owned, non-symlink regular files with no
group/other permissions. Secrets are never accepted directly on the command
line. Repair and rule updates are transactional and retain root-only rollback
copies.
EOF
}

crowdsec_install_command() {
    local role=standalone listen=127.0.0.1:8080 lapi_url=''
    local machine_credentials='' bouncer_key_file=''
    local -a controller_nodes=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --role|--listen|--controller-node|--lapi-url|--machine-credentials|--bouncer-key-file)
                [[ -n "${2:-}" && "$2" != -* ]] || die_code "$EX_USAGE" "Missing value for $1."
                case "$1" in
                    --role) role="$2" ;;
                    --listen) listen="$2" ;;
                    --controller-node) controller_nodes+=("$2") ;;
                    --lapi-url) lapi_url="$2" ;;
                    --machine-credentials) machine_credentials="$2" ;;
                    --bouncer-key-file) bouncer_key_file="$2" ;;
                esac
                shift 2
                ;;
            --help|-h|help) show_usage; exit 0 ;;
            *) die_code "$EX_USAGE" "Unknown CrowdSec install option: $1" ;;
        esac
    done

    crowdsec_validate_role "$role" || exit $?
    if [[ "$role" = node ]]; then
        [[ -n "$lapi_url" ]] || die_code "$EX_USAGE" 'Node role requires --lapi-url.'
        [[ "$listen" = 127.0.0.1:8080 ]] \
            || die_code "$EX_USAGE" '--listen is not valid for node role.'
        crowdsec_validate_url "$lapi_url" || exit $?
        [[ -n "$machine_credentials" && -n "$bouncer_key_file" ]] \
            || die_code "$EX_USAGE" 'Node role requires both credential files.'
        (( ${#controller_nodes[@]} == 0 )) \
            || die_code "$EX_USAGE" '--controller-node is valid only for controller role.'
    else
        [[ -z "$lapi_url$machine_credentials" ]] \
            || die_code "$EX_USAGE" '--lapi-url and --machine-credentials are node-only.'
        crowdsec_validate_role_listen "$role" "$listen" || exit $?
        if [[ "$role" = controller ]]; then
            (( ${#controller_nodes[@]} > 0 )) \
                || die_code "$EX_USAGE" 'Controller role requires --controller-node.'
        elif (( ${#controller_nodes[@]} != 0 )); then
            die_code "$EX_USAGE" '--controller-node is valid only for controller role.'
        fi
    fi

    check_root
    vhost_security_require_ready || exit $?
    crowdsec_install "$role" "$listen" "$lapi_url" "$machine_credentials" "$bouncer_key_file" \
        "${controller_nodes[@]}"
}

crowdsec_capi_enable_command() {
    local sharing=off community=on blocklists=off direct_origin=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --direct-origin)
                direct_origin=1
                shift
                ;;
            --sharing|--pull-community|--pull-blocklists)
                [[ "${2:-}" = on || "${2:-}" = off ]] \
                    || die_code "$EX_USAGE" "$1 requires 'on' or 'off'."
                case "$1" in
                    --sharing) sharing="$2" ;;
                    --pull-community) community="$2" ;;
                    --pull-blocklists) blocklists="$2" ;;
                esac
                shift 2
                ;;
            --help|-h|help) show_usage; exit 0 ;;
            *) die_code "$EX_USAGE" "Unknown CrowdSec capi enable option: $1" ;;
        esac
    done
    check_root
    crowdsec_capi_enable "$sharing" "$community" "$blocklists" "$direct_origin"
}

case "${1:-}" in
    install)
        shift
        crowdsec_install_command "$@"
        ;;
    status)
        shift
        [[ $# -eq 0 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec status'
        crowdsec_status
        ;;
    inspect)
        shift
        [[ $# -eq 0 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec inspect'
        crowdsec_inspect
        ;;
    repair)
        shift
        [[ $# -eq 0 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec repair'
        check_root
        crowdsec_repair
        ;;
    rules)
        shift
        case "${1:-}" in
            update)
                [[ $# -eq 1 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec rules update'
                check_root
                crowdsec_rules_update
                ;;
            schedule)
                [[ $# -eq 2 ]] \
                    || die_code "$EX_USAGE" 'Usage: lnmp crowdsec rules schedule {enable|status|disable}'
                case "$2" in
                    enable)
                        check_root
                        crowdsec_rules_schedule_enable
                        ;;
                    status) crowdsec_rules_schedule_status ;;
                    disable)
                        check_root
                        crowdsec_rules_schedule_disable
                        ;;
                    *) die_code "$EX_USAGE" 'Usage: lnmp crowdsec rules schedule {enable|status|disable}' ;;
                esac
                ;;
            *) die_code "$EX_USAGE" 'Usage: lnmp crowdsec rules {update|schedule}' ;;
        esac
        ;;
    capi)
        shift
        case "${1:-}" in
            enable)
                shift
                crowdsec_capi_enable_command "$@"
                ;;
            disable)
                [[ $# -eq 1 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec capi disable'
                check_root
                crowdsec_capi_disable
                ;;
            status)
                shift
                case "${1:-}" in
                    '') crowdsec_capi_status 0 ;;
                    --remote)
                        [[ $# -eq 1 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec capi status [--remote]'
                        crowdsec_capi_status 1
                        ;;
                    *) die_code "$EX_USAGE" 'Usage: lnmp crowdsec capi status [--remote]' ;;
                esac
                ;;
            *) die_code "$EX_USAGE" 'Usage: lnmp crowdsec capi {enable|disable|status}' ;;
        esac
        ;;
    allow)
        shift
        [[ "${1:-}" = add && $# -eq 2 ]] || die_code "$EX_USAGE" 'Usage: lnmp crowdsec allow add <IP-or-CIDR>'
        check_root
        crowdsec_allow_add "$2"
        ;;
    --help|-h|help) show_usage ;;
    '') show_usage; exit "$EX_USAGE" ;;
    *) show_usage; exit "$EX_USAGE" ;;
esac
