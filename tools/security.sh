#!/usr/bin/env bash
# tools/security.sh — Reconcile existing LNMP security configuration.
# shellcheck disable=SC1091
set -u

TOOLS_DIR="$(cd "$(dirname "$0")" && pwd)"
LNMP_DIR="$(cd "${TOOLS_DIR}/.." && pwd)"

source "${LNMP_DIR}/lnmp.conf"
# shellcheck source=/dev/null
[[ -f "${LNMP_DIR}/lnmp.conf.local" ]] && source "${LNMP_DIR}/lnmp.conf.local"
# shellcheck source=../lib/common.sh
source "${LNMP_DIR}/lib/common.sh"
# shellcheck source=../lib/fail2ban.sh
source "${LNMP_DIR}/lib/fail2ban.sh"
# shellcheck source=../lib/php.sh
source "${LNMP_DIR}/lib/php.sh"
# shellcheck source=../lib/security_repair.sh
source "${LNMP_DIR}/lib/security_repair.sh"
# shellcheck source=../lib/vhost_security.sh
source "${LNMP_DIR}/lib/vhost_security.sh"

show_usage() {
    cat <<'EOF'
Usage:
  lnmp security {fail2ban|php-script-guard|wordpress-hardening|unknown-host|service-logs|php-baseline|php-opcache|php-exception-privacy|vhost-modes}

Commands:
  fail2ban          Install or reconcile managed SSH/Nginx jails. Optional:
                    --mdt-log <absolute-path> enables the direct MXP_F2B_V1 jail.
  php-script-guard  Add missing-script guards to unguarded FastCGI locations
                    and PHP-case guards to recognized generic handlers.
  wordpress-hardening
                    Return 404 for WordPress plugin directory entry points,
                    plugin-root readme.txt files, and PHP-family files under
                    wp-content/uploads, without blocking public assets.
  unknown-host      Replace only the default HTTP/TLS servers with rejecting
                    catch-alls, creating the default TLS certificate if absent.
  service-logs      Restrict active service logs and install daily 365-day
                    rotation, replacing only single-purpose overlapping policy.
  php-baseline      Disable session upload progress and hide function arguments
                    in production exception traces, then validate and reload
                    PHP-FPM transactionally.
  php-opcache       Reconcile a RAM-sized OPcache profile, explicitly disable
                    JIT, validate CLI and PHP-FPM, then reload transactionally.
  php-exception-privacy
                    Compatibility name for php-baseline.
  vhost-modes       Install the shared per-vhost policy selector without
                    replacing existing vhost files.

Each command backs up changed files under /var/backups/lnmp and validates the
affected configuration before completion. Nginx repairs reload only after a
successful complete configuration test and restore originals after failure.
The WordPress repair also waits for a stable worker handoff and rolls back
after interruption.
Service-log repair preserves file contents and operator policies that manage
anything outside /home/wwwlogs. PHP baseline repair changes only the effective
managed security overlay. OPcache repair owns only `opcache.ini`, refuses
competing directives, and restores its prior profile if validation fails.
Vhost-mode repair adds one stable HTTP-level include and preserves all
operator-owned vhosts. New sites default to managed protection; use
`lnmp vhost security <domain> --mode unmanaged` for an explicit opt-out.
EOF
}

reject_extra_args() {
    local usage="$1"
    shift
    [[ $# -eq 0 ]] && return 0
    show_usage
    die_code "$EX_USAGE" "Unexpected argument: $1. Usage: ${usage}"
}

case "${1:-}" in
    fail2ban)
        shift
        fail2ban_log="${Fail2ban_MDT_Log:-}"
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --mdt-log)
                    [[ $# -ge 2 && -n "$2" ]] \
                        || die_code "$EX_USAGE" 'Usage: lnmp security fail2ban [--mdt-log <absolute-path>]'
                    fail2ban_log="$2"
                    shift 2
                    ;;
                --help|-h|help)
                    echo 'Usage: lnmp security fail2ban [--mdt-log <absolute-path>]'
                    exit 0
                    ;;
                *)
                    die_code "$EX_USAGE" "Unexpected argument: $1. Usage: lnmp security fail2ban [--mdt-log <absolute-path>]"
                    ;;
            esac
        done
        security_fail2ban "$fail2ban_log"
        ;;
    php-script-guard)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security php-script-guard'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security php-script-guard' "$@"
        security_php_script_guard
        ;;
    wordpress-hardening)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security wordpress-hardening'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security wordpress-hardening' "$@"
        security_wordpress_hardening
        ;;
    unknown-host)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security unknown-host'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security unknown-host' "$@"
        security_unknown_host
        ;;
    service-logs)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security service-logs'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security service-logs' "$@"
        security_service_logs
        ;;
    php-baseline)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security php-baseline'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security php-baseline' "$@"
        security_php_baseline
        ;;
    php-opcache)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security php-opcache'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security php-opcache' "$@"
        security_php_opcache
        ;;
    php-exception-privacy)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security php-exception-privacy'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security php-exception-privacy' "$@"
        security_php_exception_privacy
        ;;
    vhost-modes)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security vhost-modes'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security vhost-modes' "$@"
        security_vhost_modes
        ;;
    --help|-h|help) show_usage; exit 0 ;;
    '') show_usage; exit "$EX_USAGE" ;;
    *) show_usage; exit "$EX_USAGE" ;;
esac
