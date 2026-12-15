#!/usr/bin/env bash
# lib/fail2ban.sh — Transactional Fail2ban reconciliation for existing hosts.

_fail2ban_restore() {
    local backup_dir="$1" target name failed=0
    shift
    for target in "$@"; do
        name=$(printf '%s' "$target" | sha256sum | awk '{print $1}')
        if [[ -f "${backup_dir}/${name}" ]]; then
            mkdir -p -- "$(dirname "$target")" \
                && install -m 0644 "${backup_dir}/${name}" "$target" || failed=1
        else
            rm -f -- "$target" || failed=1
        fi
    done
    return "$failed"
}

_fail2ban_restore_and_mark_rollback() {
    local backup_dir="$1"
    shift
    _fail2ban_restore "$backup_dir" "$@" || true
    printf 'rolled-back\n' > "${backup_dir}/status"
}

_fail2ban_render_base_jail() {
    cat <<'EOF'
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 5

[sshd]
enabled = true
backend = systemd
port = ssh

[nginx-http-auth]
enabled = true
port = http,https
filter = nginx-http-auth
logpath = /home/wwwlogs/*.log
EOF
}

_fail2ban_render_mdt_jail() {
    local log_path="$1"
    cat <<EOF
[mxp-wordpress-direct-file]
enabled = true
filter = mxp-wordpress-direct-file
logpath = ${log_path}
logtimezone = UTC
maxretry = 1
findtime = 600
bantime = 3600
EOF
}

fail2ban_reconcile() {
    local mdt_log_path="${1:-${Fail2ban_MDT_Log:-}}"
    local etc_dir="${FAIL2BAN_ETC_DIR:-/etc/fail2ban}"
    local filter_source="${FAIL2BAN_FILTER_SOURCE:-${cur_dir}/conf/fail2ban/filter.d/mxp-wordpress-direct-file.conf}"
    local client="${FAIL2BAN_CLIENT_BIN:-fail2ban-client}"
    local systemctl_bin="${FAIL2BAN_SYSTEMCTL:-systemctl}"
    local apt_get="${FAIL2BAN_APT_GET:-apt-get}"
    local backup_root="${FAIL2BAN_BACKUP_ROOT:-/var/backups/lnmp}"
    local base_jail="${etc_dir}/jail.d/lnmp.local"
    local mdt_jail="${etc_dir}/jail.d/lnmp-mxp-wordpress.local"
    local filter_dest="${etc_dir}/filter.d/mxp-wordpress-direct-file.conf"
    local temp_dir backup_dir target name changed=0 validation_log
    local -a targets=("$base_jail" "$mdt_jail" "$filter_dest")

    if [[ -n "$mdt_log_path" ]]; then
        validate_abs_path 'Fail2ban MDT log' "$mdt_log_path"
        [[ -f "$mdt_log_path" && ! -L "$mdt_log_path" && -r "$mdt_log_path" ]] \
            || die_code "$EX_USAGE" "Fail2ban MDT log must be a readable regular file, not a symlink: ${mdt_log_path}"
        [[ -f "$filter_source" && ! -L "$filter_source" ]] \
            || die_code "$EX_UNAVAILABLE" "Managed MXP_F2B_V1 filter is unavailable: ${filter_source}"
    fi

    if ! command -v "$client" >/dev/null 2>&1; then
        wait_apt_lock
        "$apt_get" -y install fail2ban 2>&1 | tee -a "$LOG_FILE"
        [[ ${PIPESTATUS[0]} -eq 0 ]] \
            || die_code "$EX_UNAVAILABLE" 'Fail2ban package installation failed.'
    fi

    temp_dir=$(mktemp -d) || return 1
    _fail2ban_render_base_jail > "${temp_dir}/base"
    if [[ -n "$mdt_log_path" ]]; then
        _fail2ban_render_mdt_jail "$mdt_log_path" > "${temp_dir}/mdt"
        cp -- "$filter_source" "${temp_dir}/filter" || { rm -rf -- "$temp_dir"; return 1; }
    fi

    cmp -s "${temp_dir}/base" "$base_jail" || changed=1
    if [[ -n "$mdt_log_path" ]]; then
        cmp -s "${temp_dir}/mdt" "$mdt_jail" || changed=1
        cmp -s "${temp_dir}/filter" "$filter_dest" || changed=1
    elif [[ -e "$mdt_jail" || -e "$filter_dest" ]]; then
        changed=1
    fi

    if (( changed == 0 )); then
        rm -rf -- "$temp_dir"
        "$client" -t \
            || die_code "$EX_UNAVAILABLE" 'Fail2ban configuration validation failed.'
        "$systemctl_bin" enable --now fail2ban >/dev/null \
            || die_code "$EX_UNAVAILABLE" 'Fail2ban could not be enabled and started.'
        "$systemctl_bin" is-active --quiet fail2ban \
            || die_code "$EX_UNAVAILABLE" 'Fail2ban did not reach the active state.'
        printf 'Fail2ban configuration is already current.\n'
        return 0
    fi

    install -d -m 0700 "$backup_root" || { rm -rf -- "$temp_dir"; return 1; }
    backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-fail2ban-XXXXXX") \
        || { rm -rf -- "$temp_dir"; return 1; }
    chmod 0700 "$backup_dir"
    for target in "${targets[@]}"; do
        name=$(printf '%s' "$target" | sha256sum | awk '{print $1}')
        if [[ -e "$target" ]]; then
            [[ -f "$target" && ! -L "$target" ]] \
                || { rm -rf -- "$temp_dir"; die_code "$EX_USAGE" "Refusing non-regular managed Fail2ban path: ${target}"; }
            cp -p -- "$target" "${backup_dir}/${name}" \
                || { rm -rf -- "$temp_dir"; return 1; }
        fi
    done
    printf 'in-progress\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"

    mkdir -p -- "$(dirname "$base_jail")" "$(dirname "$filter_dest")" || {
        rm -rf -- "$temp_dir"
        return 1
    }
    if ! install -m 0644 "${temp_dir}/base" "$base_jail"; then
        rm -rf -- "$temp_dir"
        _fail2ban_restore_and_mark_rollback "$backup_dir" "${targets[@]}"
        return 1
    fi
    if [[ -n "$mdt_log_path" ]]; then
        if ! install -m 0644 "${temp_dir}/mdt" "$mdt_jail" \
            || ! install -m 0644 "${temp_dir}/filter" "$filter_dest"; then
            rm -rf -- "$temp_dir"
            _fail2ban_restore_and_mark_rollback "$backup_dir" "${targets[@]}"
            return 1
        fi
    elif ! rm -f -- "$mdt_jail" "$filter_dest"; then
        rm -rf -- "$temp_dir"
        _fail2ban_restore_and_mark_rollback "$backup_dir" "${targets[@]}"
        return 1
    fi
    rm -rf -- "$temp_dir"

    validation_log="${backup_dir}/validation.log"
    if ! "$client" -t >"$validation_log" 2>&1 \
        || ! "$systemctl_bin" enable fail2ban >>"$validation_log" 2>&1 \
        || ! "$systemctl_bin" restart fail2ban >>"$validation_log" 2>&1 \
        || ! "$systemctl_bin" is-active --quiet fail2ban >>"$validation_log" 2>&1; then
        chmod 0600 "$validation_log"
        _fail2ban_restore_and_mark_rollback "$backup_dir" "${targets[@]}"
        "$client" -t >>"$validation_log" 2>&1 && "$systemctl_bin" restart fail2ban >>"$validation_log" 2>&1 || true
        printf 'Fail2ban reconciliation failed and was rolled back. Backup: %s\n' "$backup_dir" >&2
        return 1
    fi

    chmod 0600 "$validation_log"
    printf 'completed\n' > "${backup_dir}/status"
    printf 'Fail2ban configuration reconciled.\nBackup: %s\n' "$backup_dir"
}

security_fail2ban() {
    check_root
    fail2ban_reconcile "${1:-${Fail2ban_MDT_Log:-}}"
}
