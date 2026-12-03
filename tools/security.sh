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
  lnmp security {php-script-guard|unknown-host}

Commands:
  php-script-guard  Add a 404 existence guard only to unguarded PHP FastCGI
                    location blocks, then test and reload Nginx transactionally.
  unknown-host      Replace only the default HTTP/TLS servers with rejecting
                    catch-alls, creating the default TLS certificate if absent.

Each command backs up changed files under /var/backups/lnmp, validates the
complete Nginx configuration, reloads only on success, and restores the
original state if validation or reload fails. PHP script repair preserves
existing vhost behavior and inherited PATH_INFO guards.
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
    --help|-h|help) show_usage; exit 0 ;;
    '') show_usage; exit "$EX_USAGE" ;;
    *) show_usage; exit "$EX_USAGE" ;;
esac
