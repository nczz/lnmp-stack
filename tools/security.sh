#!/usr/bin/env bash
# tools/security.sh — Reconcile existing LNMP security configuration.
# shellcheck disable=SC1091
set -u

TOOLS_DIR="$(cd "$(dirname "$0")" && pwd)"
LNMP_DIR="$(cd "${TOOLS_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${LNMP_DIR}/lib/common.sh"
# shellcheck source=../lib/security_repair.sh
source "${LNMP_DIR}/lib/security_repair.sh"

show_usage() {
    cat <<'EOF'
Usage:
  lnmp security {php-script-guard|unknown-host|service-logs|php-exception-privacy}

Commands:
  php-script-guard  Add a 404 existence guard only to unguarded PHP FastCGI
                    location blocks, then test and reload Nginx transactionally.
  unknown-host      Replace only the default HTTP/TLS servers with rejecting
                    catch-alls, creating the default TLS certificate if absent.
  service-logs      Restrict active service logs and install daily 365-day
                    rotation, replacing only single-purpose overlapping policy.
  php-exception-privacy
                    Hide function arguments in production exception traces,
                    then validate and reload PHP-FPM transactionally.

Each command backs up changed files under /var/backups/lnmp and validates the
affected configuration before completion. Nginx repairs reload only after a
successful complete configuration test and restore originals after failure.
Service-log repair preserves file contents and operator policies that manage
anything outside /home/wwwlogs. PHP privacy repair changes only the managed
security overlay and restores it if PHP-FPM validation or reload fails.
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
    php-script-guard)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security php-script-guard'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security php-script-guard' "$@"
        security_php_script_guard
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
    php-exception-privacy)
        shift
        case "${1:-}" in
            --help|-h|help) echo 'Usage: lnmp security php-exception-privacy'; exit 0 ;;
        esac
        reject_extra_args 'lnmp security php-exception-privacy' "$@"
        security_php_exception_privacy
        ;;
    --help|-h|help) show_usage; exit 0 ;;
    '') show_usage; exit "$EX_USAGE" ;;
    *) show_usage; exit "$EX_USAGE" ;;
esac
