#!/usr/bin/env bash
# tools/cloudflare.sh — Optional Cloudflare edge controls.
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

show_usage() {
    cat <<'EOF'
Usage:
  lnmp cloudflare real-ip update
  lnmp cloudflare real-ip {status|inspect}
  lnmp cloudflare aop enable <domain> --ca-file /path/origin-pull-ca.pem
  lnmp cloudflare aop disable <domain>
  lnmp cloudflare edge-sync install --config-file /private/config.yaml
  lnmp cloudflare edge-sync {status|inspect}
  lnmp cloudflare proxy-only enable --listen IP:443
  lnmp cloudflare proxy-only disable --listen IP:443
  lnmp cloudflare proxy-only inspect

Cloudflare integration is optional. real-ip update downloads both official
Cloudflare CIDR lists over HTTPS, validates them, renders ngx_http_realip_module
configuration, and reloads Nginx transactionally. It does not require an API
token and does not restrict direct origin access. AOP changes only the named
vhost's HTTPS server and requires the matching edge-side AOP configuration.
edge-sync reads Cloudflare and CrowdSec credentials only from a root-owned
private file. proxy-only uses a persistent nftables table and accepts only a
dedicated IP:443 whose vhosts all have managed AOP; HTTP/80 remains unchanged.
EOF
}

case "${1:-}" in
    real-ip)
        shift
        case "${1:-}" in
            update)
                [[ $# -eq 1 ]] || die_code "$EX_USAGE" 'Usage: lnmp cloudflare real-ip update'
                check_root
                _repair_vhost_security_modes
                cloudflare_real_ip_update
                ;;
            status)
                [[ $# -eq 1 ]] || die_code "$EX_USAGE" 'Usage: lnmp cloudflare real-ip status'
                cloudflare_real_ip_status
                ;;
            inspect)
                [[ $# -eq 1 ]] || die_code "$EX_USAGE" 'Usage: lnmp cloudflare real-ip inspect'
                cloudflare_real_ip_inspect
                ;;
            --help|-h|help) show_usage ;;
            *) show_usage; exit "$EX_USAGE" ;;
        esac
        ;;
    aop)
        shift
        case "${1:-}" in
            enable)
                [[ $# -eq 4 && "${3:-}" = --ca-file && -n "${4:-}" ]] \
                    || die_code "$EX_USAGE" \
                        'Usage: lnmp cloudflare aop enable <domain> --ca-file <CA.pem>'
                check_root
                cloudflare_aop_set enable "$2" "$4"
                ;;
            disable)
                [[ $# -eq 2 ]] \
                    || die_code "$EX_USAGE" 'Usage: lnmp cloudflare aop disable <domain>'
                check_root
                cloudflare_aop_set disable "$2"
                ;;
            --help|-h|help) show_usage ;;
            *) show_usage; exit "$EX_USAGE" ;;
        esac
        ;;
    edge-sync)
        shift
        case "${1:-}" in
            install)
                [[ $# -eq 3 && "${2:-}" = --config-file && -n "${3:-}" ]] \
                    || die_code "$EX_USAGE" \
                        'Usage: lnmp cloudflare edge-sync install --config-file <private.yaml>'
                check_root
                cloudflare_edge_sync_install "$3"
                ;;
            status)
                [[ $# -eq 1 ]] \
                    || die_code "$EX_USAGE" 'Usage: lnmp cloudflare edge-sync status'
                cloudflare_edge_sync_status
                ;;
            inspect)
                [[ $# -eq 1 ]] \
                    || die_code "$EX_USAGE" 'Usage: lnmp cloudflare edge-sync inspect'
                cloudflare_edge_sync_inspect
                ;;
            --help|-h|help) show_usage ;;
            *) show_usage; exit "$EX_USAGE" ;;
        esac
        ;;
    proxy-only)
        shift
        case "${1:-}" in
            enable|disable)
                action="$1"
                [[ $# -eq 3 && "${2:-}" = --listen && -n "${3:-}" ]] \
                    || die_code "$EX_USAGE" \
                        "Usage: lnmp cloudflare proxy-only ${action} --listen IP:443"
                check_root
                "cloudflare_proxy_${action}" "$3"
                ;;
            inspect)
                [[ $# -eq 1 ]] \
                    || die_code "$EX_USAGE" 'Usage: lnmp cloudflare proxy-only inspect'
                cloudflare_proxy_inspect
                ;;
            --help|-h|help) show_usage ;;
            *) show_usage; exit "$EX_USAGE" ;;
        esac
        ;;
    --help|-h|help) show_usage ;;
    *) show_usage; exit "$EX_USAGE" ;;
esac
