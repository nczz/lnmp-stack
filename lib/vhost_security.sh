#!/usr/bin/env bash
# lib/vhost_security.sh — Shared per-vhost security-mode configuration.

vhost_security_validate_mode() {
    case "$1" in
        managed|api|webhook|observe|unmanaged) return 0 ;;
        *)
            printf "Invalid security mode '%s'. Use managed, api, webhook, observe, or unmanaged.\n" "$1" >&2
            return "$EX_USAGE"
            ;;
    esac
}

_vhost_security_conf_dir() {
    printf '%s' "${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}"
}

_vhost_security_modes_dir() {
    printf '%s' "${VHOST_SECURITY_DIR:-$(_vhost_security_conf_dir)/security/vhost_modes.d}"
}

vhost_security_mode_path() {
    local domain="$1"
    printf '%s/%s.conf' "$(_vhost_security_modes_dir)" "$domain"
}

vhost_security_is_ready() {
    local conf_dir main map_file modes_dir enforcement_dir
    conf_dir=$(_vhost_security_conf_dir)
    main="${conf_dir}/nginx.conf"
    map_file="${conf_dir}/security/vhost_security.conf"
    modes_dir=$(_vhost_security_modes_dir)
    enforcement_dir="${conf_dir}/security/enforcement.d"

    [[ -f "$main" && ! -L "$main" && -f "$map_file" && ! -L "$map_file" \
        && -d "$modes_dir" && ! -L "$modes_dir" \
        && -d "$enforcement_dir" && ! -L "$enforcement_dir" ]] || return 1
    grep -Eq '^[[:space:]]*include[[:space:]]+security/vhost_security\.conf[[:space:]]*;' "$main" \
        && grep -Eq "^[[:space:]]*map[[:space:]]+\\\$host[[:space:]]+\\\$lnmp_security_mode[[:space:]]*\\{" "$map_file" \
        && grep -Eq '^[[:space:]]*default[[:space:]]+(managed|api|webhook|observe|unmanaged)[[:space:]]*;' "$map_file" \
        && grep -Eq '^[[:space:]]*include[[:space:]]+security/vhost_modes\.d/\*\.conf[[:space:]]*;' "$map_file" \
        && grep -Eq '^[[:space:]]*include[[:space:]]+security/enforcement\.d/\*\.conf[[:space:]]*;' "$map_file"
}

vhost_security_edge_is_ready() {
    local conf_dir map_file edge_dir
    vhost_security_is_ready || return 1
    conf_dir=$(_vhost_security_conf_dir)
    map_file="${conf_dir}/security/vhost_security.conf"
    edge_dir="${conf_dir}/security/edge.d"
    [[ -d "$edge_dir" && ! -L "$edge_dir" ]] \
        && grep -Eq '^[[:space:]]*include[[:space:]]+security/edge\.d/\*\.conf[[:space:]]*;' "$map_file"
}

vhost_security_require_edge_ready() {
    vhost_security_edge_is_ready && return 0
    printf '%s\n' \
        'Per-vhost security edge includes are not installed. Run: lnmp --yes security vhost-modes' >&2
    return "$EX_UNAVAILABLE"
}

vhost_security_require_ready() {
    vhost_security_is_ready && return 0
    printf '%s\n' \
        'Per-vhost security modes are not installed. Run: lnmp --yes security vhost-modes' >&2
    return "$EX_UNAVAILABLE"
}

vhost_security_names_from_file() {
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


vhost_security_render_mode_file() {
    local mode="$1" output="$2"
    shift 2
    local name

    vhost_security_validate_mode "$mode" || return $?
    (($# > 0)) || {
        printf 'At least one vhost name is required for a security mode.\n' >&2
        return "$EX_USAGE"
    }

    : > "$output" || return 1
    for name in "$@"; do
        validate_certificate_domain "$name"
        printf '%s %s;\n' "$name" "$mode" >> "$output" || return 1
    done
}

_vhost_security_mark_status() {
    local backup_dir="$1" status="$2"
    printf '%s\n' "$status" > "${backup_dir}/status" \
        && chmod 0600 "${backup_dir}/status"
}

_vhost_security_restore_file() {
    local target="$1" backup="$2" target_dir target_name restore_temp

    if [[ "$backup" = ABSENT ]]; then
        rm -f -- "$target" || return 1
        return 0
    fi

    target_dir="${target%/*}"
    target_name="${target##*/}"
    restore_temp=$(mktemp "${target_dir}/.${target_name}.rollback.XXXXXX") || return 1
    if ! cp -p -- "$backup" "$restore_temp" || ! mv -- "$restore_temp" "$target"; then
        rm -f -- "$restore_temp"
        return 1
    fi
    return 0
}

_vhost_security_restore_mode() {
    local target="$1" backup="$2" nginx_bin="$3" systemctl_bin="$4"
    local service="$5" backup_dir="$6" restore_failed=0

    _vhost_security_restore_file "$target" "$backup" || restore_failed=1
    if (( restore_failed == 0 )) \
            && "$nginx_bin" -t >/dev/null 2>&1 \
            && "$systemctl_bin" reload "$service" \
            && "$systemctl_bin" is-active --quiet "$service" \
            && _vhost_security_mark_status "$backup_dir" rolled-back; then
        printf 'Vhost security mode rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi

    _vhost_security_mark_status "$backup_dir" rollback-failed || true
    printf 'Vhost security mode rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

vhost_security_set() (
    local domain="$1" mode="$2"
    local conf_dir vhost_dir vhost_file modes_dir target temp='' backup_root backup_dir=''
    local backup=ABSENT names_output
    local nginx_bin="${NGINX_BIN:-${LNMP_NGINX_BIN:-/usr/local/nginx/sbin/nginx}}"
    local systemctl_bin="${SYSTEMCTL_BIN:-${LNMP_SYSTEMCTL_BIN:-systemctl}}"
    local service="${LNMP_NGINX_SERVICE:-nginx}"
    local mutation=0 committed=0 rollback_rc=0
    local -a names=()

    validate_domain "$domain"
    vhost_security_validate_mode "$mode" || return $?
    vhost_security_require_ready || return $?

    conf_dir=$(_vhost_security_conf_dir)
    vhost_dir="${VHOST_DIR:-${conf_dir}/vhost}"
    vhost_file="${vhost_dir}/${domain}.conf"
    modes_dir=$(_vhost_security_modes_dir)
    target=$(vhost_security_mode_path "$domain")
    backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"

    [[ -x "$nginx_bin" ]] || {
        printf 'Nginx binary is unavailable: %s\n' "$nginx_bin" >&2
        return "$EX_UNAVAILABLE"
    }
    "$systemctl_bin" is-active --quiet "$service" || {
        printf 'Nginx service is not active; refusing configuration mutation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$nginx_bin" -t >/dev/null 2>&1 || {
        printf 'Existing Nginx configuration is invalid; refusing configuration mutation.\n' >&2
        return 1
    }
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" && ! -L "$target" ]] || {
            printf 'Security mode target must be a regular, non-symlink file: %s\n' "$target" >&2
            return 1
        }
    fi

    names_output=$(vhost_security_names_from_file "$vhost_file") || return $?
    [[ -n "$names_output" ]] || {
        printf 'No server_name values found in vhost: %s\n' "$vhost_file" >&2
        return "$EX_UNAVAILABLE"
    }
    mapfile -t names <<< "$names_output"

    temp=$(mktemp "${modes_dir}/.${domain}.XXXXXX") || return 1
    if ! vhost_security_render_mode_file "$mode" "$temp" "${names[@]}"; then
        rm -f -- "$temp"
        return 1
    fi
    chmod 0644 "$temp"
    if [[ -f "$target" ]] && cmp -s -- "$target" "$temp"; then
        rm -f -- "$temp"
        printf 'Vhost %s security mode is already %s.\n' "$domain" "$mode"
        return 0
    fi

    mkdir -p "$backup_root" || { rm -f -- "$temp"; return 1; }
    backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-vhost-security-${domain}-XXXXXX") \
        || { rm -f -- "$temp"; return 1; }
    chmod 0700 "$backup_dir"
    if [[ -f "$target" ]]; then
        backup="${backup_dir}/${domain}.conf"
        cp -p -- "$target" "$backup" || { rm -f -- "$temp"; return 1; }
    fi
    printf '%s\t%s\n' "$backup" "$target" > "${backup_dir}/manifest" \
        || { rm -f -- "$temp"; return 1; }
    chmod 0600 "${backup_dir}/manifest"
    _vhost_security_mark_status "$backup_dir" pending || { rm -f -- "$temp"; return 1; }

    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _vhost_security_set_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        rm -f -- "$temp" || true
        if (( mutation != 0 && committed == 0 )); then
            _vhost_security_restore_mode "$target" "$backup" "$nginx_bin" \
                "$systemctl_bin" "$service" "$backup_dir" || rollback_rc=$?
            if (( rollback_rc != 0 && exit_code == 0 )); then
                exit_code=1
            fi
        fi
        exit "$exit_code"
    }
    trap _vhost_security_set_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    mutation=1
    mv -- "$temp" "$target" \
        && "$nginx_bin" -t >/dev/null 2>&1 \
        && "$systemctl_bin" reload "$service" \
        && "$systemctl_bin" is-active --quiet "$service" \
        || return 1

    _vhost_security_mark_status "$backup_dir" completed || return 1
    committed=1
    printf 'Vhost %s security mode set to %s.\n' "$domain" "$mode"
    printf 'Backup: %s\n' "$backup_dir"
)

vhost_security_sync_names() (
    local domain="$1" backup_dir="$2"
    shift 2
    local target mode temp='' backup transaction_dir
    local nginx_bin="${NGINX_BIN:-${LNMP_NGINX_BIN:-/usr/local/nginx/sbin/nginx}}"
    local systemctl_bin="${SYSTEMCTL_BIN:-${LNMP_SYSTEMCTL_BIN:-systemctl}}"
    local service="${LNMP_NGINX_SERVICE:-nginx}"
    local mutation=0 committed=0 rollback_rc=0

    vhost_security_is_ready || return 1
    target=$(vhost_security_mode_path "$domain")
    [[ -e "$target" || -L "$target" ]] || return 1
    [[ -f "$target" && ! -L "$target" ]] || {
        printf 'Security mode target must be a regular, non-symlink file: %s\n' "$target" >&2
        return 2
    }
    mode=$(awk '
        /^[[:space:]]*(#|$)/ { next }
        NF != 2 || $2 !~ /;$/ { exit 2 }
        {
            current = $2
            sub(/;$/, "", current)
            if (mode != "" && current != mode) exit 3
            mode = current
        }
        END {
            if (mode == "") exit 4
            print mode
        }
    ' "$target") || {
        printf 'Cannot parse vhost security mode file: %s\n' "$target" >&2
        return 2
    }
    vhost_security_validate_mode "$mode" || return 2

    temp=$(mktemp "$(_vhost_security_modes_dir)/.${domain}.sync.XXXXXX") || return 2
    if ! vhost_security_render_mode_file "$mode" "$temp" "$@"; then
        rm -f -- "$temp"
        return 2
    fi
    chmod 0644 "$temp"
    if cmp -s -- "$target" "$temp"; then
        rm -f -- "$temp"
        return 1
    fi

    [[ -x "$nginx_bin" ]] || {
        rm -f -- "$temp"
        printf 'Nginx binary is unavailable: %s\n' "$nginx_bin" >&2
        return 2
    }
    "$systemctl_bin" is-active --quiet "$service" || {
        rm -f -- "$temp"
        printf 'Nginx service is not active; refusing configuration mutation.\n' >&2
        return 2
    }
    "$nginx_bin" -t >/dev/null 2>&1 || {
        rm -f -- "$temp"
        printf 'Existing Nginx configuration is invalid; refusing configuration mutation.\n' >&2
        return 2
    }

    transaction_dir="${backup_dir}/vhost-security"
    [[ ! -L "$backup_dir" && ! -L "$transaction_dir" ]] || {
        rm -f -- "$temp"
        printf 'Vhost security backup directory must not be a symlink: %s\n' "$backup_dir" >&2
        return 2
    }
    mkdir -p "$transaction_dir" || { rm -f -- "$temp"; return 2; }
    chmod 0700 "$backup_dir" "$transaction_dir"
    backup="${transaction_dir}/${domain}.conf"
    if [[ -e "$backup" || -L "$backup" ]]; then
        [[ -f "$backup" && ! -L "$backup" ]] || {
            rm -f -- "$temp"
            printf 'Vhost security backup must be a regular, non-symlink file: %s\n' "$backup" >&2
            return 2
        }
    else
        cp -p -- "$target" "$backup" || { rm -f -- "$temp"; return 2; }
    fi
    printf '%s\t%s\n' "$backup" "$target" > "${transaction_dir}/manifest" \
        || { rm -f -- "$temp"; return 2; }
    chmod 0600 "${transaction_dir}/manifest"
    _vhost_security_mark_status "$transaction_dir" pending \
        || { rm -f -- "$temp"; return 2; }

    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _vhost_security_sync_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        rm -f -- "$temp" || true
        if (( mutation != 0 && committed == 0 )); then
            _vhost_security_restore_mode "$target" "$backup" "$nginx_bin" \
                "$systemctl_bin" "$service" "$transaction_dir" || rollback_rc=$?
            if (( rollback_rc != 0 && exit_code == 0 )); then
                exit_code=2
            fi
        fi
        exit "$exit_code"
    }
    trap _vhost_security_sync_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    mutation=1
    mv -- "$temp" "$target" \
        && "$nginx_bin" -t >/dev/null 2>&1 \
        && "$systemctl_bin" reload "$service" \
        && "$systemctl_bin" is-active --quiet "$service" \
        || return 2

    _vhost_security_mark_status "$transaction_dir" completed || return 2
    committed=1
    return 0
)

vhost_security_restore_backup() {
    local backup_dir="$1" backup target
    [[ -d "${backup_dir}/vhost-security" ]] || return 0
    for backup in "${backup_dir}"/vhost-security/*.conf; do
        [[ -f "$backup" && ! -L "$backup" ]] || continue
        target="$(_vhost_security_modes_dir)/$(basename "$backup")"
        cp -p -- "$backup" "$target" || return 1
    done
}

vhost_security_sync_vhost() {
    local domain="$1" backup_dir="$2" vhost_file="$3" names_output
    local -a names=()

    vhost_security_is_ready || return 1
    [[ -e "$(vhost_security_mode_path "$domain")" || -L "$(vhost_security_mode_path "$domain")" ]] || return 1
    names_output=$(vhost_security_names_from_file "$vhost_file") || return 2
    [[ -n "$names_output" ]] || {
        printf 'No server_name values found in vhost: %s\n' "$vhost_file" >&2
        return 2
    }
    mapfile -t names <<< "$names_output"
    vhost_security_sync_names "$domain" "$backup_dir" "${names[@]}"
}

_vhost_security_render_map() {
    local output="$1" mode="${Vhost_Default_Security_Mode:-managed}"
    local template="${LNMP_VHOST_SECURITY_TEMPLATE:-}"

    vhost_security_validate_mode "$mode" || return $?
    if [[ -z "$template" ]]; then
        template="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/conf/nginx/vhost_security.conf"
    fi
    [[ -f "$template" && ! -L "$template" ]] || {
        printf 'Vhost security template is unavailable: %s\n' "$template" >&2
        return "$EX_UNAVAILABLE"
    }
    sed "s|{{DEFAULT_SECURITY_MODE}}|${mode}|g" "$template" > "$output"
}

_vhost_security_restore_repair() {
    local nginx_conf="$1" nginx_backup="$2" map_file="$3" map_backup="$4"
    local nginx_bin="$5" systemctl_bin="$6" service="$7" backup_dir="$8"
    shift 8
    local item existed path restore_failed=0

    _vhost_security_restore_file "$nginx_conf" "$nginx_backup" || restore_failed=1
    _vhost_security_restore_file "$map_file" "$map_backup" || restore_failed=1
    for item in "$@"; do
        existed="${item%%|*}"
        path="${item#*|}"
        if [[ "$existed" = 0 && ( -e "$path" || -L "$path" ) ]]; then
            rmdir -- "$path" || restore_failed=1
        fi
    done

    if (( restore_failed == 0 )) \
            && "$nginx_bin" -t >/dev/null 2>&1 \
            && "$systemctl_bin" reload "$service" \
            && "$systemctl_bin" is-active --quiet "$service" \
            && _vhost_security_mark_status "$backup_dir" rolled-back; then
        printf 'Vhost security-mode repair rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi

    _vhost_security_mark_status "$backup_dir" rollback-failed || true
    printf 'Vhost security-mode repair rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

_repair_vhost_security_modes() (
    local conf_dir nginx_conf security_dir modes_dir enforcement_dir edge_dir map_file
    local nginx_temp='' map_temp='' map_temp_dir path render_rc
    local backup_root backup_dir='' nginx_backup map_backup=ABSENT changed=0
    local security_existed=0 modes_existed=0 enforcement_existed=0 edge_existed=0
    local mutation=0 committed=0 rollback_rc=0
    local nginx_bin="${LNMP_NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
    local systemctl_bin="${LNMP_SYSTEMCTL_BIN:-systemctl}"
    local service="${LNMP_NGINX_SERVICE:-nginx}"

    conf_dir=$(_vhost_security_conf_dir)
    nginx_conf="${conf_dir}/nginx.conf"
    security_dir="${conf_dir}/security"
    modes_dir=$(_vhost_security_modes_dir)
    enforcement_dir="${security_dir}/enforcement.d"
    edge_dir="${security_dir}/edge.d"
    map_file="${security_dir}/vhost_security.conf"
    backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"

    [[ -x "$nginx_bin" ]] || {
        printf 'Nginx binary is unavailable: %s\n' "$nginx_bin" >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -f "$nginx_conf" && ! -L "$nginx_conf" ]] || {
        printf 'Nginx configuration must be a regular, non-symlink file: %s\n' "$nginx_conf" >&2
        return "$EX_UNAVAILABLE"
    }
    for path in "$security_dir" "$modes_dir" "$enforcement_dir" "$edge_dir"; do
        if [[ -e "$path" || -L "$path" ]]; then
            [[ -d "$path" && ! -L "$path" ]] || {
                printf 'Nginx security path must be a directory, not a symlink: %s\n' "$path" >&2
                return 1
            }
        fi
    done
    if [[ -e "$map_file" || -L "$map_file" ]]; then
        [[ -f "$map_file" && ! -L "$map_file" ]] || {
            printf 'Vhost security map must be a regular, non-symlink file: %s\n' "$map_file" >&2
            return 1
        }
    fi
    "$systemctl_bin" is-active --quiet "$service" || {
        printf 'Nginx service is not active; refusing configuration mutation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$nginx_bin" -t >/dev/null 2>&1 || {
        printf 'Existing Nginx configuration is invalid; refusing configuration mutation.\n' >&2
        return 1
    }

    nginx_temp=$(mktemp "${conf_dir}/.nginx.conf.vhost-security.XXXXXX") || return 1
    if grep -Eq '^[[:space:]]*include[[:space:]]+security/vhost_security\.conf[[:space:]]*;' "$nginx_conf"; then
        cp -p -- "$nginx_conf" "$nginx_temp"
    elif ! awk '
        !inserted && /^[[:space:]]*include[[:space:]]+(default_catch_all\.conf|vhost\/\*\.conf)[[:space:]]*;/ {
            print "    # Per-vhost policy selection; enforcement modules consume this variable."
            print "    include security/vhost_security.conf;"
            print ""
            inserted = 1
        }
        { print }
        END { if (!inserted) exit 3 }
    ' "$nginx_conf" > "$nginx_temp"; then
        rm -f -- "$nginx_temp"
        printf 'Cannot locate the Nginx HTTP include section; no files changed.\n' >&2
        return 1
    fi

    map_temp_dir="$conf_dir"
    [[ ! -d "$security_dir" ]] || map_temp_dir="$security_dir"
    map_temp=$(mktemp "${map_temp_dir}/.vhost_security.XXXXXX") || {
        rm -f -- "$nginx_temp"
        return 1
    }
    _vhost_security_render_map "$map_temp" || {
        render_rc=$?
        rm -f -- "$nginx_temp" "$map_temp"
        return "$render_rc"
    }
    chmod 0644 "$nginx_temp" "$map_temp"

    cmp -s -- "$nginx_conf" "$nginx_temp" || changed=1
    [[ -f "$map_file" ]] && cmp -s -- "$map_file" "$map_temp" || changed=1
    for path in "$security_dir" "$modes_dir" "$enforcement_dir" "$edge_dir"; do
        [[ -d "$path" && ! -L "$path" ]] || changed=1
    done
    if (( changed == 0 )); then
        rm -f -- "$nginx_temp" "$map_temp"
        printf 'Per-vhost security modes are already current.\n'
        return 0
    fi

    [[ ! -d "$security_dir" ]] || security_existed=1
    [[ ! -d "$modes_dir" ]] || modes_existed=1
    [[ ! -d "$enforcement_dir" ]] || enforcement_existed=1
    [[ ! -d "$edge_dir" ]] || edge_existed=1

    mkdir -p "$backup_root" || { rm -f -- "$nginx_temp" "$map_temp"; return 1; }
    backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-vhost-security-modes-XXXXXX") \
        || { rm -f -- "$nginx_temp" "$map_temp"; return 1; }
    chmod 0700 "$backup_dir"
    nginx_backup="${backup_dir}/nginx.conf"
    cp -p -- "$nginx_conf" "$nginx_backup" \
        || { rm -f -- "$nginx_temp" "$map_temp"; return 1; }
    if [[ -f "$map_file" ]]; then
        map_backup="${backup_dir}/vhost_security.conf"
        cp -p -- "$map_file" "$map_backup" \
            || { rm -f -- "$nginx_temp" "$map_temp"; return 1; }
    fi
    printf '%s\t%s\n%s\t%s\n' "$nginx_backup" "$nginx_conf" "$map_backup" "$map_file" \
        > "${backup_dir}/manifest" || { rm -f -- "$nginx_temp" "$map_temp"; return 1; }
    chmod 0600 "${backup_dir}/manifest"
    _vhost_security_mark_status "$backup_dir" pending \
        || { rm -f -- "$nginx_temp" "$map_temp"; return 1; }

    # shellcheck disable=SC2329  # Invoked indirectly by EXIT.
    _vhost_security_repair_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        rm -f -- "$nginx_temp" "$map_temp" || true
        if (( mutation != 0 && committed == 0 )); then
            _vhost_security_restore_repair "$nginx_conf" "$nginx_backup" \
                "$map_file" "$map_backup" "$nginx_bin" "$systemctl_bin" \
                "$service" "$backup_dir" \
                "${edge_existed}|${edge_dir}" \
                "${enforcement_existed}|${enforcement_dir}" \
                "${modes_existed}|${modes_dir}" \
                "${security_existed}|${security_dir}" || rollback_rc=$?
            if (( rollback_rc != 0 && exit_code == 0 )); then
                exit_code=1
            fi
        fi
        exit "$exit_code"
    }
    trap _vhost_security_repair_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    mutation=1
    mkdir -p "$security_dir" "$modes_dir" "$enforcement_dir" "$edge_dir" \
        && mv -- "$nginx_temp" "$nginx_conf" \
        && mv -- "$map_temp" "$map_file" \
        && "$nginx_bin" -t >/dev/null 2>&1 \
        && "$systemctl_bin" reload "$service" \
        && "$systemctl_bin" is-active --quiet "$service" \
        || return 1

    _vhost_security_mark_status "$backup_dir" completed || return 1
    committed=1
    printf 'Per-vhost security modes installed.\n'
    printf 'Backup: %s\n' "$backup_dir"
)

security_vhost_modes() {
    check_root
    _repair_vhost_security_modes
}
