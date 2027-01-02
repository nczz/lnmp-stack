#!/usr/bin/env bash
# tools/vhost.sh — Virtual host management
# Interactive or CLI mode
set -euo pipefail

VHOST_DIR="${VHOST_DIR:-/usr/local/nginx/conf/vhost}"
WEBROOT_BASE="${WEBROOT_BASE:-/home/wwwroot}"
REWRITE_DIR="${REWRITE_DIR:-/usr/local/nginx/conf/rewrite}"
NGINX_BIN="${NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-systemctl}"
WEB_OWNER="${WEB_OWNER:-www:www}"
VHOST_SECURITY_DIR="${VHOST_SECURITY_DIR:-/usr/local/nginx/conf/security/vhost_modes.d}"
LNMP_BACKUP_ROOT="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"
CLOUDFLARE_AOP_DIR="${CLOUDFLARE_AOP_DIR:-/etc/lnmp/cloudflare/aop}"

# Load shared config + helpers (is_interactive, die_code, EX_* codes).
_LNMP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -f "${_LNMP_DIR}/lnmp.conf" ]] && source "${_LNMP_DIR}/lnmp.conf"
# shellcheck source=/dev/null
[[ -f "${_LNMP_DIR}/lnmp.conf.local" ]] && source "${_LNMP_DIR}/lnmp.conf.local"
[[ -f "${_LNMP_DIR}/lib/common.sh" ]] && source "${_LNMP_DIR}/lib/common.sh"
# shellcheck source=/dev/null
source "${_LNMP_DIR}/lib/vhost_security.sh"
# shellcheck source=/dev/null
source "${_LNMP_DIR}/lib/vhost_canonical.sh"

show_add_usage() {
    cat <<'EOF'
Usage:
  lnmp vhost add <domain> [options]
  vhost.sh add <domain> [options]

Required:
  <domain>                 Primary ASCII/punycode DNS name.

Options:
  --domains "d1 d2"        Additional DNS aliases. With DNS-01, a left-most
                           wildcard such as *.example.com is accepted.
  --webroot /path          Absolute web root; default: /home/wwwroot/<domain>.
  --rewrite name           Existing rewrite rule basename: wordpress, laravel,
                           thinkphp, yii2, discuzx, none.
  --security-mode mode     managed (default), api, webhook, observe, or
                           unmanaged. The shared selector must be installed.
  --ssl                    Issue/install Let's Encrypt certificate after vhost
                           reloads successfully.
  --challenge http|dns     SSL challenge type; default: http.
  --dns-provider name      DNS-01 hook: dns_cf, dns_aws, dns_ali, or dns_dp.
  --dns-credentials file   Optional root/operator-owned mode-600 credential file.
  --dns-sleep seconds      Optional DNS propagation wait, 1-3600.
  --redirect               With --ssl, force HTTP -> HTTPS 301 redirect.
  --canonical-domain name  Redirect every declared alias to this exact domain.
                           The target must be <domain> or one of --domains.
  --help, -h               Show this help.

Agent / CI rules:
  - Use lnmp --yes vhost add ... to guarantee no prompts.
  - Missing/invalid domain, alias, webroot, rewrite, security mode, or DNS
    option exits 64 before writing root-owned Nginx config.
  - --ssl defaults to HTTP-01. DNS-01 is explicit and requires a supported DNS
    provider plus least-privilege credentials or an AWS IAM role.
  - The HTTP vhost is reloaded before either certificate challenge runs.
  - Canonical redirects preserve the request path and query string, exempt
    HTTP-01, and never add an implicit DNS name or certificate SAN.

Examples:
  lnmp --yes vhost add example.com --rewrite wordpress
  lnmp --yes vhost add example.com --domains "www.example.com" --ssl \
    --redirect --canonical-domain example.com
  lnmp --yes vhost add api.example.com --security-mode api
  lnmp --yes vhost add example.com --domains "*.example.com" --ssl \
    --challenge dns --dns-provider dns_cf \
    --dns-credentials /etc/lnmp/cloudflare-dns.env --redirect
EOF
}

_require_option_arg() {
    local opt="$1" value="${2:-}"
    [[ -n "$value" && "$value" != -* ]] || {
        show_add_usage
        die_code "$EX_USAGE" "Missing value for ${opt}."
    }
}

_validate_rewrite() {
    local rewrite="$1"
    [[ "$rewrite" =~ ^[A-Za-z0-9_-]+$ ]] \
        || die_code "$EX_USAGE" "Invalid rewrite rule '${rewrite}'."
    [[ -f "${REWRITE_DIR}/${rewrite}.conf" ]] \
        || die_code "$EX_USAGE" "Rewrite rule not found: ${rewrite}"
}
_vhost_transaction_dir() {
    local action="$1" domain="$2" backup_dir
    install -d -m 0700 "$LNMP_BACKUP_ROOT" || return 1
    backup_dir=$(mktemp -d \
        "${LNMP_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-vhost-${action}-${domain}-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf '%s' "$backup_dir"
}

_vhost_restore_add() {
    local conf_temp="$1" conf_file="$2" mode_temp="$3" mode_file="$4"
    local backup_dir="$5" failed=0
    # A source disappearing is the durable indication that its mv completed.
    # This remains correct when a signal arrives between mv and the next shell
    # statement.
    if [[ ! -e "$conf_temp" && ! -L "$conf_temp" ]]; then
        rm -f -- "$conf_file" || failed=1
    fi
    if [[ -n "$mode_temp" && ! -e "$mode_temp" && ! -L "$mode_temp" ]]; then
        rm -f -- "$mode_file" || failed=1
    fi
    rm -f -- "$conf_temp" "$mode_temp"
    if (( failed == 0 )) \
            && "$NGINX_BIN" -t >/dev/null 2>&1 \
            && "$SYSTEMCTL_BIN" reload nginx \
            && "$SYSTEMCTL_BIN" is-active --quiet nginx; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        printf 'Vhost activation rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    printf 'Vhost activation rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

_vhost_activate_add() (
    local conf_temp="$1" conf_file="$2" mode_temp="$3" mode_file="$4" domain="$5"
    local backup_dir transaction_started=0 committed=0
    backup_dir=$(_vhost_transaction_dir add "$domain") || return "$EX_UNAVAILABLE"

    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _vhost_add_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        if (( transaction_started != 0 && committed == 0 )); then
            _vhost_restore_add "$conf_temp" "$conf_file" "$mode_temp" "$mode_file" \
                "$backup_dir" || exit_code=$EX_TEMPFAIL
        else
            rm -f -- "$conf_temp" "$mode_temp"
        fi
        exit "$exit_code"
    }
    trap _vhost_add_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    transaction_started=1
    mv -- "$conf_temp" "$conf_file" || return "$EX_UNAVAILABLE"
    if [[ -n "$mode_temp" ]]; then
        mv -- "$mode_temp" "$mode_file" || return "$EX_UNAVAILABLE"
    fi
    "$NGINX_BIN" -t >/dev/null 2>&1 \
        && "$SYSTEMCTL_BIN" reload nginx \
        && "$SYSTEMCTL_BIN" is-active --quiet nginx \
        || return "$EX_TEMPFAIL"
    printf 'completed\n' > "${backup_dir}/status" || return "$EX_UNAVAILABLE"
    committed=1
)

_vhost_restore_delete() {
    local conf_file="$1" conf_saved="$2" mode_file="$3" mode_saved="$4"
    local backup_dir="$5" failed=0
    if [[ -f "$conf_saved" && ! -L "$conf_saved" ]]; then
        mv -- "$conf_saved" "$conf_file" || failed=1
    elif [[ ! -f "$conf_file" || -L "$conf_file" ]]; then
        failed=1
    fi
    if [[ -n "$mode_saved" ]]; then
        if [[ -f "$mode_saved" && ! -L "$mode_saved" ]]; then
            mv -- "$mode_saved" "$mode_file" || failed=1
        elif [[ ! -f "$mode_file" || -L "$mode_file" ]]; then
            failed=1
        fi
    fi
    if (( failed == 0 )) \
            && "$NGINX_BIN" -t >/dev/null 2>&1 \
            && "$SYSTEMCTL_BIN" reload nginx \
            && "$SYSTEMCTL_BIN" is-active --quiet nginx; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        printf 'Vhost removal rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status"
    printf 'Vhost removal rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

_vhost_stage_delete() (
    local conf_file="$1" mode_file="$2" domain="$3"
    local conf_saved="${conf_file}.lnmp-delete.$$" mode_saved=""
    local backup_dir transaction_started=0 committed=0
    backup_dir=$(_vhost_transaction_dir delete "$domain") || return "$EX_UNAVAILABLE"
    if [[ -f "$mode_file" ]]; then
        mode_saved="${mode_file}.lnmp-delete.$$"
    fi
    [[ ! -e "$conf_saved" && ! -L "$conf_saved" ]] || return "$EX_UNAVAILABLE"
    [[ -z "$mode_saved" || ( ! -e "$mode_saved" && ! -L "$mode_saved" ) ]] \
        || return "$EX_UNAVAILABLE"

    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _vhost_delete_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        if (( transaction_started != 0 && committed == 0 )); then
            _vhost_restore_delete "$conf_file" "$conf_saved" "$mode_file" \
                "$mode_saved" "$backup_dir" || exit_code=$EX_TEMPFAIL
        elif (( committed != 0 )); then
            rm -f -- "$conf_saved" "$mode_saved"
        fi
        exit "$exit_code"
    }
    trap _vhost_delete_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    transaction_started=1
    mv -- "$conf_file" "$conf_saved" || return "$EX_UNAVAILABLE"
    if [[ -n "$mode_saved" ]]; then
        mv -- "$mode_file" "$mode_saved" || return "$EX_UNAVAILABLE"
    fi
    "$NGINX_BIN" -t >/dev/null 2>&1 \
        && "$SYSTEMCTL_BIN" reload nginx \
        && "$SYSTEMCTL_BIN" is-active --quiet nginx \
        || return "$EX_TEMPFAIL"
    printf 'completed\n' > "${backup_dir}/status" || return "$EX_UNAVAILABLE"
    committed=1
)



vhost_add() {
    local domain="" more_domains="" webroot="" rewrite="none" enable_ssl="n" force_redirect="n"
    local challenge="http" dns_provider="" dns_credentials="" dns_sleep=""
    local canonical_domain=""
    local security_mode="${Vhost_Default_Security_Mode:-managed}" security_mode_explicit=0

    # Parse CLI args
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --domains)         _require_option_arg "$1" "${2:-}"; more_domains="$2"; shift 2 ;;
            --webroot)         _require_option_arg "$1" "${2:-}"; webroot="$2"; shift 2 ;;
            --rewrite)         _require_option_arg "$1" "${2:-}"; rewrite="$2"; shift 2 ;;
            --security-mode)   _require_option_arg "$1" "${2:-}"; security_mode="$2"; security_mode_explicit=1; shift 2 ;;
            --challenge)       _require_option_arg "$1" "${2:-}"; challenge="$2"; shift 2 ;;
            --dns-provider)    _require_option_arg "$1" "${2:-}"; dns_provider="$2"; shift 2 ;;
            --dns-credentials) _require_option_arg "$1" "${2:-}"; dns_credentials="$2"; shift 2 ;;
            --dns-sleep)       _require_option_arg "$1" "${2:-}"; dns_sleep="$2"; shift 2 ;;
            --canonical-domain) _require_option_arg "$1" "${2:-}"; canonical_domain="$2"; shift 2 ;;
            --ssl)             enable_ssl="y"; shift ;;
            --redirect)        force_redirect="y"; shift ;;
            --help|-h)         show_add_usage; exit 0 ;;
            -*)         show_add_usage; die_code "$EX_USAGE" "Unknown option: $1" ;;
            *)          [[ -z "$domain" ]] && domain="$1" || more_domains="${more_domains:+$more_domains }$1"; shift ;;
        esac
    done

    # Fill missing values: prompt interactively, or fail fast in non-interactive mode.
    if [[ -z "$domain" ]]; then
        if is_interactive; then
            read -r -p "Domain name (e.g. example.com): " domain
            [[ -n "$domain" ]] || die_code "$EX_USAGE" "Domain cannot be empty."

            read -r -p "More domains (space-separated, or empty): " more_domains
            if [[ -n "$more_domains" ]]; then
                read -r -p "Canonical domain (declared name, or empty): " canonical_domain
            fi

            [[ -n "$webroot" ]] || {
                local default_root="${WEBROOT_BASE}/${domain}"
                read -r -p "Web root [${default_root}]: " webroot
                webroot="${webroot:-$default_root}"
            }

            echo "Available rewrite rules:"
            local rule_file
            for rule_file in "${REWRITE_DIR}"/*.conf; do
                [[ -f "$rule_file" ]] || continue
                echo "  $(basename "$rule_file" .conf)"
            done
            read -r -p "Rewrite rule (or 'none') [${rewrite}]: " input_rewrite
            rewrite="${input_rewrite:-$rewrite}"

            read -r -p "Enable SSL via Let's Encrypt? [y/N]: " enable_ssl
        else
            die_code "$EX_USAGE" "Domain required. Usage: vhost.sh add <domain> [--domains \"...\"] [--webroot /path] [--rewrite name] [--security-mode mode] [--ssl] [--redirect] [--canonical-domain name]"
        fi
    fi

    webroot="${webroot:-${WEBROOT_BASE}/${domain}}"
    validate_domain "$domain"
    vhost_security_validate_mode "$security_mode" || exit $?
    if (( security_mode_explicit == 1 )); then
        vhost_security_require_ready || exit $?
    fi
    [[ "$challenge" = http || "$challenge" = dns ]] \
        || die_code "$EX_USAGE" "Invalid challenge '${challenge}'. Use http or dns."
    if [[ ! "${enable_ssl}" =~ ^[Yy]$ && ( "$challenge" != http || -n "$dns_provider$dns_credentials$dns_sleep" ) ]]; then
        die_code "$EX_USAGE" "DNS challenge options require --ssl."
    fi
    if [[ "$challenge" = http ]]; then
        [[ -z "$dns_provider$dns_credentials$dns_sleep" ]] \
            || die_code "$EX_USAGE" "DNS options require --challenge dns."
    else
        [[ -n "$dns_provider" ]] \
            || die_code "$EX_USAGE" "DNS-01 requires --dns-provider."
        validate_dns_provider "$dns_provider"
        [[ -z "$dns_credentials" ]] || validate_private_file "DNS credentials file" "$dns_credentials"
        if [[ -n "$dns_sleep" ]]; then
            if [[ ! "$dns_sleep" =~ ^[0-9]+$ ]] \
                || (( dns_sleep < 1 || dns_sleep > 3600 )); then
                die_code "$EX_USAGE" "--dns-sleep must be an integer from 1 to 3600."
            fi
        fi
    fi
    local -a more_domain_list=()
    local alias normalized seen=",${domain,,},"
    if [[ -n "$more_domains" ]]; then
        read -r -a more_domain_list <<< "$more_domains"
        for alias in "${more_domain_list[@]}"; do
            if [[ "$challenge" = dns ]]; then
                validate_certificate_domain "$alias"
            else
                validate_domain "$alias"
            fi
            normalized="${alias,,}"
            [[ "$seen" != *",${normalized},"* ]] \
                || die_code "$EX_USAGE" "Duplicate vhost domain: ${alias}"
            seen+="${normalized},"
        done
    fi
    [[ -z "$canonical_domain" ]] \
        || vhost_canonical_validate_names "$canonical_domain" "$domain" "${more_domain_list[@]}"
    validate_abs_path "webroot" "$webroot"
    _validate_rewrite "$rewrite"

    local server_names="$domain"
    ((${#more_domain_list[@]} > 0)) && server_names="${domain} ${more_domain_list[*]}"
    local conf_file="${VHOST_DIR}/${domain}.conf"
    local conf_temp mode_file="" mode_temp=""
    [[ ! -e "$conf_file" && ! -L "$conf_file" ]] \
        || die_code "$EX_USAGE" "Vhost configuration already exists: ${conf_file}"

    if vhost_security_is_ready; then
        mode_file=$(vhost_security_mode_path "$domain")
        [[ ! -e "$mode_file" && ! -L "$mode_file" ]] \
            || die_code "$EX_USAGE" "Vhost security mode already exists: ${mode_file}"
        mode_temp=$(mktemp "${VHOST_SECURITY_DIR}/.${domain}.XXXXXX") \
            || die_code "$EX_UNAVAILABLE" "Cannot stage vhost security mode."
        if ! vhost_security_render_mode_file "$security_mode" "$mode_temp" \
                "$domain" "${more_domain_list[@]}"; then
            rm -f -- "$mode_temp"
            exit 1
        fi
        chmod 0644 "$mode_temp"
    fi

    # Create the webroot only after every configuration input has been validated.
    mkdir -p "$webroot"
    chown "$WEB_OWNER" "$webroot"

    conf_temp=$(mktemp "${VHOST_DIR}/.${domain}.XXXXXX") || {
        rm -f -- "$mode_temp"
        die_code "$EX_UNAVAILABLE" "Cannot stage vhost configuration."
    }
    cat > "$conf_temp" <<EOF
server {
    listen 80;
    # listen [::]:80;
    server_name ${server_names};
    root ${webroot};
    index index.html index.htm index.php;

    access_log /home/wwwlogs/${domain}.log main;
    error_log /home/wwwlogs/${domain}.error.log;

    include rewrite/${rewrite}.conf;

    location ~* \.php(?:/|\$) {
        if (\$uri !~ \.php\$) { return 404; }
        include php_fastcgi.conf;
        fastcgi_param PHP_ADMIN_VALUE "open_basedir=${webroot}:/tmp/:/proc/";
    }

    location ~ /\. {
        deny all;
    }

    location ^~ /.well-known/acme-challenge/ {
        allow all;
    }
}
EOF
    if [[ -n "$canonical_domain" ]]; then
        local canonical_rendered canonical_rc=0
        canonical_rendered=$(mktemp "${VHOST_DIR}/.${domain}.canonical.XXXXXX") || {
            rm -f -- "$conf_temp" "$mode_temp"
            die_code "$EX_UNAVAILABLE" "Cannot stage canonical-domain configuration."
        }
        vhost_canonical_render_file "$conf_temp" "$canonical_rendered" "$canonical_domain" \
            || canonical_rc=$?
        if (( canonical_rc != 0 )); then
            rm -f -- "$conf_temp" "$mode_temp" "$canonical_rendered"
            exit "$canonical_rc"
        fi
        cat "$canonical_rendered" > "$conf_temp"
        rm -f -- "$canonical_rendered"
    fi
    chmod 0644 "$conf_temp"
    local activation_rc=0
    _vhost_activate_add "$conf_temp" "$conf_file" "$mode_temp" "$mode_file" "$domain" \
        || activation_rc=$?
    if (( activation_rc != 0 )); then
        die_code "$activation_rc" \
            "Nginx rejected or interrupted the new vhost; configuration was rolled back."
    fi

    # Reload the HTTP vhost first. HTTP-01 serves its challenge there; DNS-01
    # does not require port 80 but keeps one creation path for managed sites.
    if [[ "${enable_ssl}" =~ ^[Yy]$ ]]; then
        local script_dir
        script_dir="$(cd "$(dirname "$0")" && pwd)"
        local -a ssl_args=("$domain" --challenge "$challenge")
        [[ -n "$more_domains" ]] && ssl_args+=(--domains "$more_domains")
        if [[ "$challenge" = http ]]; then
            ssl_args+=(--webroot "$webroot")
        else
            ssl_args+=(--dns-provider "$dns_provider")
            [[ -n "$dns_credentials" ]] && ssl_args+=(--dns-credentials "$dns_credentials")
            [[ -n "$dns_sleep" ]] && ssl_args+=(--dns-sleep "$dns_sleep")
        fi
        FORCE_REDIRECT="$force_redirect" bash "${script_dir}/ssl.sh" install "${ssl_args[@]}"
    fi

    echo "Virtual host ${domain} created."
    echo "  Config: ${conf_file}"
    echo "  Webroot: ${webroot}"
    [[ -z "$mode_file" ]] || echo "  Security mode: ${security_mode}"
}

vhost_del() {
    local domain="${1:-}"
    [[ -n "$domain" ]] || { is_interactive && read -r -p "Domain to remove: " domain; }
    [[ -n "$domain" ]] || die_code "$EX_USAGE" "Domain required. Usage: vhost.sh del <domain>"

    validate_domain "$domain"

    local conf_file="${VHOST_DIR}/${domain}.conf"
    local mode_file aop_ca
    mode_file=$(vhost_security_mode_path "$domain")
    aop_ca="${CLOUDFLARE_AOP_DIR}/${domain}.ca.pem"
    if [[ -e "$aop_ca" || -L "$aop_ca" ]]; then
        die_code "$EX_USAGE" \
            "Managed Cloudflare AOP state exists for ${domain}; disable proxy-only, then disable AOP. If the vhost marker is already absent, run cloudflare aop cleanup ${domain}."
    fi
    if [[ -f "$conf_file" && ! -L "$conf_file" ]]; then
        if grep -Fq 'LNMP CLOUDFLARE AOP' "$conf_file"; then
            die_code "$EX_USAGE" \
                "Managed Cloudflare AOP state exists for ${domain}; disable proxy-only, then disable AOP before deleting the vhost."
        fi
        [[ ! -e "$mode_file" || ( -f "$mode_file" && ! -L "$mode_file" ) ]] \
            || die "Security mode target is not a regular file: ${mode_file}"
        local delete_rc=0
        _vhost_stage_delete "$conf_file" "$mode_file" "$domain" || delete_rc=$?
        if (( delete_rc != 0 )); then
            die_code "$delete_rc" \
                "Nginx rejected or interrupted vhost removal; configuration was rolled back."
        fi
        echo "Vhost ${domain} removed. (Webroot preserved at ${WEBROOT_BASE}/${domain})"
        return 0
    elif [[ -e "$conf_file" || -L "$conf_file" ]]; then
        die "Vhost configuration is not a regular file: ${conf_file}"
    else
        echo "Config not found: ${conf_file}"
    fi
}

vhost_list() {
    echo "Virtual hosts:"
    printf "  %-30s %s\n" "CONFIG" "SERVER_NAME"
    printf "  %-30s %s\n" "------" "-----------"
    for f in "${VHOST_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        local name domains
        name=$(basename "$f" .conf)
        [[ "$name" = "default" ]] && continue
        domains=$(grep -m1 'server_name' "$f" | sed 's/.*server_name //;s/;//')
        printf "  %-30s %s\n" "$name" "$domains"
    done
}

show_canonical_usage() {
    cat <<'EOF'
Usage:
  lnmp vhost canonical <domain> --to <declared-domain>
  lnmp vhost canonical <domain> --off

The canonical target must already appear in the vhost's server_name values.
The command never adds DNS names or certificate SANs. Redirects use HTTP 301,
preserve the request path and query string, and exempt HTTP-01 challenges.
EOF
}

vhost_canonical() {
    local domain="" desired="" action=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --to)
                _require_option_arg "$1" "${2:-}"
                [[ -z "$action" ]] || {
                    show_canonical_usage
                    die_code "$EX_USAGE" "Use exactly one of --to or --off."
                }
                desired="$2"
                action=to
                shift 2
                ;;
            --off)
                [[ -z "$action" ]] || {
                    show_canonical_usage
                    die_code "$EX_USAGE" "Use exactly one of --to or --off."
                }
                desired=off
                action=off
                shift
                ;;
            --help|-h|help) show_canonical_usage; exit 0 ;;
            -*) show_canonical_usage; die_code "$EX_USAGE" "Unknown option: $1" ;;
            *)
                if [[ -z "$domain" ]]; then
                    domain="$1"
                else
                    show_canonical_usage
                    die_code "$EX_USAGE" "Unexpected argument: $1"
                fi
                shift
                ;;
        esac
    done
    [[ -n "$domain" && -n "$action" ]] || {
        show_canonical_usage
        die_code "$EX_USAGE" "Domain and exactly one of --to or --off are required."
    }
    vhost_canonical_set "$domain" "$desired"
}

show_security_usage() {
    cat <<'EOF'
Usage:
  lnmp vhost security <domain> --mode <mode>

Modes:
  managed    Shared browser-oriented protection (default).
  api        API-safe enforcement; never requires browser CAPTCHA.
  webhook    Webhook-safe enforcement; never requires browser CAPTCHA.
  observe    Detect and record without request blocking.
  unmanaged  Skip optional dynamic enforcement; core LNMP hardening remains.
EOF
}

vhost_security() {
    local domain="" mode=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mode) _require_option_arg "$1" "${2:-}"; mode="$2"; shift 2 ;;
            --help|-h|help) show_security_usage; exit 0 ;;
            -*) show_security_usage; die_code "$EX_USAGE" "Unknown option: $1" ;;
            *)
                if [[ -z "$domain" ]]; then
                    domain="$1"
                else
                    die_code "$EX_USAGE" "Unexpected argument: $1"
                fi
                shift
                ;;
        esac
    done
    [[ -n "$domain" && -n "$mode" ]] || {
        show_security_usage
        die_code "$EX_USAGE" "Domain and --mode are required."
    }
    vhost_security_set "$domain" "$mode"
}

show_usage() {
    cat <<'EOF'
Usage:
  lnmp vhost {add|del|list|security|canonical}
  vhost.sh {add|del|list|security|canonical}

Commands:
  add <domain> [options]       Add virtual host. See: lnmp vhost add --help
  del <domain>                 Remove vhost config; preserves webroot.
  list                         List configured virtual hosts.
  security <domain> --mode M   Change one vhost's shared security policy.
  canonical <domain> ...       Set or disable its canonical-domain policy.

Agent / CI rules:
  - Use lnmp --yes vhost ... for deterministic non-interactive execution.
  - Missing/invalid required values exit 64 instead of prompting.
  - Domains must be ordinary ASCII/punycode DNS names.
EOF
}

has_help_arg() {
    local arg
    for arg in "$@"; do
        case "$arg" in --help|-h|help) return 0 ;; esac
    done
    return 1
}

reject_extra_args() {
    local usage="$1"
    shift
    [[ $# -eq 0 ]] && return 0
    show_usage
    die_code "$EX_USAGE" "Unexpected argument: $1. Usage: ${usage}"
}



case "${1:-}" in
    add)  shift; vhost_add "$@" ;;
    del)
        shift
        if has_help_arg "$@"; then echo "Usage: lnmp vhost del <domain>"; exit 0; fi
        [[ $# -le 1 ]] || { show_usage; die_code "$EX_USAGE" "Unexpected argument: $2"; }
        vhost_del "$@"
        ;;
    security)
        shift
        vhost_security "$@"
        ;;
    canonical)
        shift
        vhost_canonical "$@"
        ;;
    list|ls)
        shift
        if has_help_arg "$@"; then echo "Usage: lnmp vhost list"; exit 0; fi
        reject_extra_args "lnmp vhost list" "$@"
        vhost_list
        ;;
    --help|-h|help) show_usage; exit 0 ;;
    "")
        show_usage
        exit 64
        ;;
    *)
        show_usage
        exit 64
        ;;
esac
