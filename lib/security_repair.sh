#!/usr/bin/env bash
# lib/security_repair.sh — Transactional reconciliation for existing security configuration.

_rewrite_php_script_guards_file() {
    local source_file="$1" output_file="$2"

    if ! awk '
        function brace_delta(line, text, opens, closes) {
            text = line
            sub(/[[:space:]]*#.*/, "", text)
            opens = gsub(/\{/, "{", text)
            closes = gsub(/\}/, "}", text)
            return opens - closes
        }

        function normalize(line, clean) {
            clean = line
            sub(/[[:space:]]*#.*/, "", clean)
            sub(/^[[:space:]]*/, "", clean)
            sub(/[[:space:]]*$/, "", clean)
            gsub(/[[:space:]]+/, " ", clean)
            return clean
        }

        function classify_php_location(line, clean) {
            clean = normalize(line)
            sub(/[[:space:]]*\{[[:space:]]*$/, "", clean)
            if (clean == "location ~ \\.php$" ||
                    clean == "location ~* \\.php$" ||
                    clean == "location ~* \\.php(?:/|$)") {
                return "script"
            }
            if (clean == "location ~ [^/]\\.php(/|$)" ||
                    clean == "location ~* [^/]\\.php(/|$)") {
                return "pathinfo"
            }
            return ""
        }

        function inspect_line(line, clean) {
            clean = normalize(line)
            if (clean ~ /^#/) {
                return
            }
            if (clean ~ /^fastcgi_pass[[:space:]]/) {
                has_fastcgi = 1
            }
            if (clean ~ /^try_files[[:space:]].*[[:space:]]+=[[:space:]]*404[[:space:]]*;/) {
                has_guard = 1
            }
            if (clean ~ /^include[[:space:]].*(pathinfo|php_fastcgi)\.conf[[:space:]]*;/) {
                has_guard_include = 1
            }
            if (clean == "if ($uri !~ \\.php$) { return 404; }" ||
                    clean == "if ($uri !~ [^/]\\.php(/|$)) { return 404; }") {
                has_case_guard = 1
            }
        }

        function flush_location(    i, clean, indent, inserted, case_target,
                case_guard, case_inserted, line, brace_at, suffix) {
            inserted = 0
            case_inserted = 0
            case_target = ""
            case_guard = ""
            if ((has_fastcgi || has_guard_include) && php_location_kind == "script") {
                case_target = "location ~* \\.php(?:/|$)"
                case_guard = "if ($uri !~ \\.php$) { return 404; }"
            } else if ((has_fastcgi || has_guard_include) &&
                    php_location_kind == "pathinfo") {
                case_target = "location ~* [^/]\\.php(/|$)"
                case_guard = "if ($uri !~ [^/]\\.php(/|$)) { return 404; }"
            }

            match(location_lines[1], /^[[:space:]]*/)
            indent = substr(location_lines[1], RSTART, RLENGTH)
            for (i = 1; i <= buffered; i++) {
                line = location_lines[i]
                clean = normalize(line)
                if (has_fastcgi && !has_guard && !has_guard_include &&
                        !inserted && clean ~ /^fastcgi_pass[[:space:]]/) {
                    match(line, /^[[:space:]]*/)
                    print substr(line, RSTART, RLENGTH) "try_files $uri =404;"
                    inserted = 1
                }
                if (i == 1 && case_target != "") {
                    brace_at = index(line, "{")
                    suffix = ""
                    if (brace_at > 0) {
                        suffix = substr(line, brace_at)
                    }
                    line = indent case_target
                    if (suffix != "") {
                        line = line " " suffix
                    }
                }
                print line
                if (case_target != "" && !has_case_guard && !case_inserted &&
                        index(line, "{") > 0) {
                    print indent "    " case_guard
                    case_inserted = 1
                }
                delete location_lines[i]
            }
            buffered = 0
            in_location = 0
            opened = 0
            depth = 0
            has_fastcgi = 0
            has_guard = 0
            has_guard_include = 0
            has_case_guard = 0
            php_location_kind = ""
        }

        /^[[:space:]]*location[[:space:]]/ && !in_location {
            if ($0 ~ /fastcgi_pass[[:space:]]/) {
                exit 3
            }
            in_location = 1
            php_location_kind = classify_php_location($0)
        }

        in_location {
            location_lines[++buffered] = $0
            inspect_line($0)
            delta = brace_delta($0)
            if (delta > 0) {
                opened = 1
            }
            depth += delta
            if (opened && depth == 0) {
                flush_location()
            }
            next
        }

        { print }

        END {
            if (in_location) {
                exit 2
            }
        }
    ' "$source_file" > "$output_file"; then
        return 1
    fi

    # awk always terminates printed records with a newline. Preserve a legacy
    # file's exact final-newline state so an already-safe config remains byte
    # identical and does not trigger a backup or reload.
    if [[ -s "$source_file" ]] && [[ $(tail -c 1 "$source_file" | wc -l) -eq 0 ]]; then
        truncate -s -1 "$output_file"
    fi
}

_restore_php_script_guard_files() {
    local nginx_bin="$1" systemctl_bin="$2" nginx_service="$3" backup_dir="$4"
    shift 4
    local item backup_file target_file restore_failed=0

    for item in "$@"; do
        backup_file="${item%%|*}"
        target_file="${item#*|}"
        cp -p -- "$backup_file" "$target_file" || restore_failed=1
    done

    if (( restore_failed != 0 )) || ! "$nginx_bin" -t; then
        printf 'PHP script guard rollback failed; inspect backup: %s\n' "$backup_dir" >&2
        printf 'rollback-failed\n' > "${backup_dir}/status"
        return 1
    fi
    if ! "$systemctl_bin" reload "$nginx_service"; then
        printf 'PHP script guard files were restored, but Nginx reload failed. Backup: %s\n' "$backup_dir" >&2
        printf 'rollback-failed\n' > "${backup_dir}/status"
        return 1
    fi

    printf 'rolled-back\n' > "${backup_dir}/status"
    printf 'PHP script guard changes rolled back. Backup: %s\n' "$backup_dir" >&2
    return 0
}

_repair_php_script_guards() {
    local conf_dir="${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}"
    local nginx_bin="${LNMP_NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
    local systemctl_bin="${LNMP_SYSTEMCTL_BIN:-systemctl}"
    local nginx_service="${LNMP_NGINX_SERVICE:-nginx}"
    local backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"
    local file temp backup_dir='' backup_file item index
    local -a candidates=() files=() rewritten=() changed=() restore_items=()

    [[ -x "$nginx_bin" ]] || {
        printf 'Nginx binary is unavailable: %s\n' "$nginx_bin" >&2
        return "$EX_UNAVAILABLE"
    }
    "$systemctl_bin" is-active --quiet "$nginx_service" || {
        printf 'Nginx service is not active; refusing configuration mutation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$nginx_bin" -t || {
        printf 'Existing Nginx configuration is invalid; refusing configuration mutation.\n' >&2
        return 1
    }

    shopt -s nullglob
    candidates=("${conf_dir}"/enable-php*.conf "${conf_dir}"/vhost/*.conf)
    shopt -u nullglob

    # Parse every candidate before changing any file. A single unsupported or
    # malformed location must leave the host completely untouched.
    for file in "${candidates[@]}"; do
        if [[ -L "$file" ]]; then
            rm -f -- "${rewritten[@]}"
            printf 'Refusing symlinked Nginx configuration: %s\n' "$file" >&2
            return 1
        fi
        [[ -f "$file" ]] || continue

        if ! temp=$(mktemp "${file}.lnmp-php-guard.XXXXXX"); then
            rm -f -- "${rewritten[@]}"
            return 1
        fi
        if ! _rewrite_php_script_guards_file "$file" "$temp"; then
            rm -f -- "$temp" "${rewritten[@]}"
            printf 'Cannot safely parse Nginx location blocks: %s\n' "$file" >&2
            return 1
        fi
        files+=("$file")
        rewritten+=("$temp")
    done

    for index in "${!files[@]}"; do
        file="${files[$index]}"
        temp="${rewritten[$index]}"
        if cmp -s -- "$file" "$temp"; then
            rm -f -- "$temp"
            continue
        fi

        if [[ -z "$backup_dir" ]]; then
            if ! mkdir -p "$backup_root"; then
                rm -f -- "${rewritten[@]}"
                return 1
            fi
            if ! backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-nginx-security-XXXXXX"); then
                rm -f -- "${rewritten[@]}"
                return 1
            fi
            chmod 0700 "$backup_dir"
            : > "${backup_dir}/manifest"
            chmod 0600 "${backup_dir}/manifest"
        fi

        backup_file="${backup_dir}/file-${#changed[@]}.conf"
        if ! cp -p -- "$file" "$backup_file"; then
            rm -f -- "${rewritten[@]}"
            _restore_php_script_guard_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                "$backup_dir" "${restore_items[@]}" || true
            return 1
        fi
        changed+=("$file")
        item="${backup_file}|${file}"
        restore_items+=("$item")
        printf '%s\t%s\n' "$backup_file" "$file" >> "${backup_dir}/manifest"

        if ! cat "$temp" > "$file"; then
            rm -f -- "${rewritten[@]}"
            _restore_php_script_guard_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                "$backup_dir" "${restore_items[@]}" || true
            return 1
        fi
        rm -f -- "$temp"
    done

    if (( ${#changed[@]} == 0 )); then
        printf 'PHP script guards are already current.\n'
        return 0
    fi

    if "$nginx_bin" -t && "$systemctl_bin" reload "$nginx_service"; then
        printf 'completed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        printf 'PHP script guards updated in %d file(s).\n' "${#changed[@]}"
        printf 'Backup: %s\n' "$backup_dir"
        return 0
    fi

    _restore_php_script_guard_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
        "$backup_dir" "${restore_items[@]}" || true
    return 1
}

security_php_script_guard() {
    check_root
    _repair_php_script_guards
}

_restore_unknown_host_files() {
    local nginx_bin="$1" systemctl_bin="$2" nginx_service="$3" backup_dir="$4"
    shift 4
    local item backup_file target_file restore_failed=0

    for item in "$@"; do
        backup_file="${item%%|*}"
        target_file="${item#*|}"
        if [[ "$backup_file" = ABSENT ]]; then
            rm -f -- "$target_file" || restore_failed=1
        else
            cp -p -- "$backup_file" "$target_file" || restore_failed=1
        fi
    done

    if (( restore_failed != 0 )) || ! "$nginx_bin" -t; then
        printf 'Unknown-host rollback failed; inspect backup: %s\n' "$backup_dir" >&2
        printf 'rollback-failed\n' > "${backup_dir}/status"
        return 1
    fi
    if ! "$systemctl_bin" reload "$nginx_service"; then
        printf 'Unknown-host files were restored, but Nginx reload failed. Backup: %s\n' "$backup_dir" >&2
        printf 'rollback-failed\n' > "${backup_dir}/status"
        return 1
    fi

    printf 'rolled-back\n' > "${backup_dir}/status"
    printf 'Unknown-host changes rolled back. Backup: %s\n' "$backup_dir" >&2
    return 0
}

_rewrite_legacy_http_default_listener() {
    local source_file="$1" output_file="$2" add_tls_include=y

    if grep -Eq '^[[:space:]]*include[[:space:]]+([^;[:space:]]*/)?default_catch_all\.conf[[:space:]]*;' "$source_file"; then
        add_tls_include=n
    fi

    if ! awk -v add_tls_include="$add_tls_include" '
        /^[[:space:]]*listen[[:space:]]+(0\.0\.0\.0:)?80[[:space:]]/ && /default_server/ {
            if ($0 !~ /^[[:space:]]*listen[[:space:]]+(0\.0\.0\.0:)?80([[:space:]]+(default_server|reuseport))*[[:space:]]*;[[:space:]]*$/) {
                exit 3
            }
            count++
            if (count > 1) {
                exit 4
            }
            line = $0
            sub(/[[:space:]]+default_server/, "", line)
            print line
            next
        }
        add_tls_include == "y" && /^[[:space:]]*include[[:space:]]+([^;[:space:]]*\/)?vhost\/\*\.conf[[:space:]]*;/ {
            match($0, /^[[:space:]]*/)
            print substr($0, RSTART, RLENGTH) "include default_catch_all.conf;"
            tls_include_added = 1
        }
        {
            print
        }
        END {
            if (add_tls_include == "y" && !tls_include_added) {
                exit 5
            }
        }
    ' "$source_file" > "$output_file"; then
        return 1
    fi

    if [[ -s "$source_file" ]] && [[ $(tail -c 1 "$source_file" | wc -l) -eq 0 ]]; then
        truncate -s -1 "$output_file"
    fi
}

_repair_unknown_host_rejection() {
    local conf_dir="${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}"
    local nginx_bin="${LNMP_NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
    local systemctl_bin="${LNMP_SYSTEMCTL_BIN:-systemctl}"
    local nginx_service="${LNMP_NGINX_SERVICE:-nginx}"
    local backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"
    local openssl_bin="${LNMP_OPENSSL_BIN:-openssl}"
    local http_template="${LNMP_DEFAULT_HTTP_TEMPLATE:-${cur_dir}/conf/nginx/default_vhost.conf}"
    local tls_template="${LNMP_DEFAULT_TLS_TEMPLATE:-${cur_dir}/conf/nginx/default_catch_all.conf}"
    local http_target="${conf_dir}/vhost/default.conf"
    local tls_target="${conf_dir}/default_catch_all.conf"
    local cert_target="${conf_dir}/ssl/default.crt"
    local key_target="${conf_dir}/ssl/default.key"
    local nginx_conf="${conf_dir}/nginx.conf"
    local backup_dir backup_file item source target mode cert_tmp='' spec legacy_tmp=''
    local changed_count=0 legacy_changed=n
    local -a restore_items=()

    [[ -x "$nginx_bin" ]] || {
        printf 'Nginx binary is unavailable: %s\n' "$nginx_bin" >&2
        return "$EX_UNAVAILABLE"
    }
    command -v "$openssl_bin" >/dev/null 2>&1 || {
        printf 'OpenSSL is unavailable: %s\n' "$openssl_bin" >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -r "$http_template" && -r "$tls_template" ]] || {
        printf 'Unknown-host templates are unavailable.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -d "${conf_dir}/vhost" && -d "${conf_dir}/ssl" ]] || {
        printf 'Nginx vhost or SSL configuration directory is unavailable.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -f "$nginx_conf" && ! -L "$nginx_conf" ]] || {
        printf 'Main Nginx configuration must be a regular, non-symlink file: %s\n' "$nginx_conf" >&2
        return "$EX_UNAVAILABLE"
    }
    if { [[ -e "$cert_target" ]] && [[ ! -e "$key_target" ]]; } \
            || { [[ ! -e "$cert_target" ]] && [[ -e "$key_target" ]]; }; then
        printf 'Default TLS certificate pair is incomplete; refusing replacement.\n' >&2
        return 1
    fi
    if [[ -e "$cert_target" ]] \
            && { [[ ! -f "$cert_target" || -L "$cert_target" ]] \
                || [[ ! -f "$key_target" || -L "$key_target" ]]; }; then
        printf 'Default TLS certificate pair must use regular, non-symlink files.\n' >&2
        return 1
    fi
    "$systemctl_bin" is-active --quiet "$nginx_service" || {
        printf 'Nginx service is not active; refusing configuration mutation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$nginx_bin" -t || {
        printf 'Existing Nginx configuration is invalid; refusing configuration mutation.\n' >&2
        return 1
    }

    if [[ -f "$nginx_conf" ]]; then
        legacy_tmp=$(mktemp) || return 1
        if ! _rewrite_legacy_http_default_listener "$nginx_conf" "$legacy_tmp"; then
            rm -f -- "$legacy_tmp"
            printf 'Cannot safely demote the legacy HTTP default listener in %s.\n' "$nginx_conf" >&2
            return 1
        fi
        if ! cmp -s -- "$nginx_conf" "$legacy_tmp"; then
            legacy_changed=y
        fi
    fi

    if [[ "$legacy_changed" = n ]] \
            && [[ -f "$http_target" && -f "$tls_target" ]] \
            && cmp -s -- "$http_template" "$http_target" \
            && cmp -s -- "$tls_template" "$tls_target" \
            && [[ -f "$cert_target" && -f "$key_target" ]]; then
        rm -f -- "$legacy_tmp"
        printf 'Unknown-host rejection is already current.\n'
        return 0
    fi

    if ! mkdir -p "$backup_root"; then
        rm -f -- "$legacy_tmp"
        return 1
    fi
    if ! backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-nginx-unknown-host-XXXXXX"); then
        rm -f -- "$legacy_tmp"
        return 1
    fi
    chmod 0700 "$backup_dir"
    : > "${backup_dir}/manifest"
    chmod 0600 "${backup_dir}/manifest"

    if [[ "$legacy_changed" = y ]]; then
        [[ -f "$nginx_conf" && ! -L "$nginx_conf" ]] || {
            rm -f -- "$legacy_tmp"
            printf 'Refusing non-regular main Nginx configuration: %s\n' "$nginx_conf" >&2
            return 1
        }
        backup_file="${backup_dir}/file-${#restore_items[@]}"
        if ! cp -p -- "$nginx_conf" "$backup_file"; then
            rm -f -- "$legacy_tmp"
            return 1
        fi
        item="${backup_file}|${nginx_conf}"
        restore_items+=("$item")
        printf '%s\t%s\n' "$backup_file" "$nginx_conf" >> "${backup_dir}/manifest"
        if ! cat "$legacy_tmp" > "$nginx_conf"; then
            rm -f -- "$legacy_tmp"
            _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                "$backup_dir" "${restore_items[@]}" || true
            return 1
        fi
        changed_count=$((changed_count + 1))
    fi
    rm -f -- "$legacy_tmp"

    for spec in \
            "${http_template}|${http_target}|0644" \
            "${tls_template}|${tls_target}|0644"; do
        source="${spec%%|*}"
        spec="${spec#*|}"
        target="${spec%%|*}"
        mode="${spec##*|}"
        if [[ -f "$target" ]] && cmp -s -- "$source" "$target"; then
            continue
        fi

        if [[ -e "$target" ]]; then
            [[ -f "$target" && ! -L "$target" ]] || {
                printf 'Refusing non-regular Nginx configuration: %s\n' "$target" >&2
                _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                    "$backup_dir" "${restore_items[@]}" || true
                return 1
            }
            backup_file="${backup_dir}/file-${#restore_items[@]}"
            cp -p -- "$target" "$backup_file" || {
                _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                    "$backup_dir" "${restore_items[@]}" || true
                return 1
            }
        else
            backup_file=ABSENT
        fi
        item="${backup_file}|${target}"
        restore_items+=("$item")
        printf '%s\t%s\n' "$backup_file" "$target" >> "${backup_dir}/manifest"
        if ! install -m "$mode" "$source" "$target"; then
            _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                "$backup_dir" "${restore_items[@]}" || true
            return 1
        fi
        changed_count=$((changed_count + 1))
    done

    if [[ ! -e "$cert_target" && ! -e "$key_target" ]]; then
        cert_tmp=$(mktemp -d "${backup_dir}/certificate-XXXXXX") || {
            _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                "$backup_dir" "${restore_items[@]}" || true
            return 1
        }
        if ! "$openssl_bin" req -x509 -nodes -days 3650 -newkey rsa:2048 \
                -keyout "${cert_tmp}/default.key" \
                -out "${cert_tmp}/default.crt" \
                -subj '/CN=default.invalid' >/dev/null 2>&1; then
            rm -rf -- "$cert_tmp"
            _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                "$backup_dir" "${restore_items[@]}" || true
            return 1
        fi

        for spec in \
                "${cert_tmp}/default.key|${key_target}|0600" \
                "${cert_tmp}/default.crt|${cert_target}|0644"; do
            source="${spec%%|*}"
            spec="${spec#*|}"
            target="${spec%%|*}"
            mode="${spec##*|}"
            item="ABSENT|${target}"
            restore_items+=("$item")
            printf 'ABSENT\t%s\n' "$target" >> "${backup_dir}/manifest"
            if ! install -m "$mode" "$source" "$target"; then
                rm -rf -- "$cert_tmp"
                _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
                    "$backup_dir" "${restore_items[@]}" || true
                return 1
            fi
            changed_count=$((changed_count + 1))
        done
        rm -rf -- "$cert_tmp"
    fi

    if "$nginx_bin" -t && "$systemctl_bin" reload "$nginx_service"; then
        printf 'completed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        printf 'Unknown-host rejection updated in %d file(s).\n' "$changed_count"
        printf 'Backup: %s\n' "$backup_dir"
        return 0
    fi

    _restore_unknown_host_files "$nginx_bin" "$systemctl_bin" "$nginx_service" \
        "$backup_dir" "${restore_items[@]}" || true
    return 1
}

security_unknown_host() {
    check_root
    _repair_unknown_host_rejection
}

_security_stat_identity() {
    local path="$1"

    stat -c '%u|%g|%a' "$path" 2>/dev/null \
        || stat -f '%u|%g|%Lp' "$path"
}

_security_resolve_uid() {
    case "$1" in
        ''|*[!0-9]*) id -u "$1" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

_security_resolve_gid() {
    case "$1" in
        ''|*[!0-9]*)
            getent group "$1" | awk -F: 'NR == 1 { print $3 }'
            ;;
        *) printf '%s\n' "$1" ;;
    esac
}

_service_log_policy_is_single_glob() {
    local policy="$1" expected="$2"

    awk -v expected="$expected" '
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line == "" || line ~ /^#/) {
                next
            }
            if (!opened) {
                if (line != expected " {") {
                    exit 1
                }
                opened = 1
                next
            }
            if (closed || line ~ /^include([[:space:]]|$)/ || line ~ /^\//) {
                exit 1
            }
            if (line == "}") {
                closed = 1
            }
        }
        END {
            if (!opened || !closed) {
                exit 1
            }
        }
    ' "$policy"
}

_restore_service_log_state() {
    local backup_dir="$1"
    shift
    local count="$1"
    shift
    local -a policy_targets=("${@:1:count}")
    shift "$count"
    local -a policy_backups=("${@:1:count}")
    shift "$count"
    local metadata_count="$1"
    shift
    local -a metadata_paths=("${@:1:metadata_count}")
    shift "$metadata_count"
    local -a metadata_values=("${@:1:metadata_count}")
    local index path value uid gid mode

    for (( index = count - 1; index >= 0; index-- )); do
        path="${policy_targets[$index]}"
        value="${policy_backups[$index]}"
        if [[ "$value" = ABSENT ]]; then
            rm -f -- "$path"
        else
            cp -p -- "$value" "$path"
        fi
    done

    for (( index = metadata_count - 1; index >= 0; index-- )); do
        path="${metadata_paths[$index]}"
        value="${metadata_values[$index]}"
        if [[ "$value" = ABSENT ]]; then
            rm -f -- "$path"
            continue
        fi
        IFS='|' read -r uid gid mode <<< "$value"
        chown "${uid}:${gid}" "$path"
        chmod "$mode" "$path"
    done

    printf 'rolled-back\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'Service log changes rolled back. Backup: %s\n' "$backup_dir" >&2
}

_repair_service_logs() {
    local log_dir="${LNMP_LOG_DIR:-/home/wwwlogs}"
    local rotate_dest="${LNMP_LOGROTATE_DEST:-/etc/logrotate.d/lnmp}"
    local rotate_dir="${LNMP_LOGROTATE_DIR:-$(dirname "$rotate_dest")}"
    local rotate_conf="${LNMP_LOGROTATE_CONF:-/etc/logrotate.conf}"
    local rotate_template="${LNMP_LOGROTATE_TEMPLATE:-${cur_dir}/conf/logrotate/lnmp}"
    local log_owner="${LNMP_LOG_OWNER:-www}"
    local log_group="${LNMP_LOG_GROUP:-www}"
    local dir_owner="${LNMP_LOG_DIR_OWNER:-root}"
    local rotate_owner="${LNMP_LOGROTATE_OWNER:-root}"
    local rotate_group="${LNMP_LOGROTATE_GROUP:-root}"
    local rotate_bin="${LNMP_LOGROTATE_BIN:-logrotate}"
    local desired_log_uid desired_log_gid desired_dir_uid desired_rotate_uid desired_rotate_gid
    local file existing value backup_dir backup_file index needs_change=n apply_failed=0
    local -a standard_names=(
        access_nginx.log
        error_nginx.log
        php-fpm.log
        php-fpm-slow.log
        php_errors.log
        php_mail.log
    )
    local -a log_files=() overlap_files=() policy_targets=() policy_backups=()
    local -a metadata_paths=() metadata_values=()

    [[ -d "$log_dir" && ! -L "$log_dir" ]] || {
        printf 'Service log directory must be an existing, non-symlink directory: %s\n' "$log_dir" >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -d "$rotate_dir" && ! -L "$rotate_dir" ]] || {
        printf 'Logrotate configuration directory is unavailable: %s\n' "$rotate_dir" >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -f "$rotate_template" && ! -L "$rotate_template" ]] || {
        printf 'Service logrotate template is unavailable: %s\n' "$rotate_template" >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -f "$rotate_conf" && ! -L "$rotate_conf" ]] || {
        printf 'Main logrotate configuration is unavailable: %s\n' "$rotate_conf" >&2
        return "$EX_UNAVAILABLE"
    }
    command -v "$rotate_bin" >/dev/null 2>&1 || {
        printf 'logrotate is unavailable: %s\n' "$rotate_bin" >&2
        return "$EX_UNAVAILABLE"
    }

    desired_log_uid=$(_security_resolve_uid "$log_owner") || return "$EX_UNAVAILABLE"
    desired_log_gid=$(_security_resolve_gid "$log_group") || return "$EX_UNAVAILABLE"
    desired_dir_uid=$(_security_resolve_uid "$dir_owner") || return "$EX_UNAVAILABLE"
    desired_rotate_uid=$(_security_resolve_uid "$rotate_owner") || return "$EX_UNAVAILABLE"
    desired_rotate_gid=$(_security_resolve_gid "$rotate_group") || return "$EX_UNAVAILABLE"

    shopt -s nullglob
    for file in "$log_dir"/*.log; do
        [[ -f "$file" && ! -L "$file" ]] || {
            shopt -u nullglob
            printf 'Refusing non-regular service log: %s\n' "$file" >&2
            return 1
        }
        log_files+=("$file")
    done
    shopt -u nullglob

    for value in "${standard_names[@]}"; do
        file="${log_dir}/${value}"
        for existing in "${log_files[@]}"; do
            [[ "$existing" = "$file" ]] && continue 2
        done
        if [[ -e "$file" || -L "$file" ]]; then
            printf 'Refusing non-regular service log: %s\n' "$file" >&2
            return 1
        fi
        log_files+=("$file")
    done

    shopt -s nullglob
    for file in "$rotate_dir"/*; do
        [[ "$file" = "$rotate_dest" ]] && continue
        if grep -Fq -- "${log_dir}/" "$file" 2>/dev/null; then
            [[ -f "$file" && ! -L "$file" ]] || {
                shopt -u nullglob
                printf 'Refusing non-regular overlapping logrotate policy: %s\n' "$file" >&2
                return 1
            }
            _service_log_policy_is_single_glob "$file" "${log_dir}/*.log" || {
                shopt -u nullglob
                printf 'Overlapping logrotate policy also manages other assets: %s\n' "$file" >&2
                return 1
            }
            overlap_files+=("$file")
        fi
    done
    shopt -u nullglob

    if [[ -e "$rotate_dest" || -L "$rotate_dest" ]]; then
        [[ -f "$rotate_dest" && ! -L "$rotate_dest" ]] || {
            printf 'Refusing non-regular logrotate target: %s\n' "$rotate_dest" >&2
            return 1
        }
        if ! cmp -s -- "$rotate_template" "$rotate_dest"; then
            _service_log_policy_is_single_glob "$rotate_dest" "${log_dir}/*.log" || {
                printf 'Existing logrotate target manages unrelated assets: %s\n' "$rotate_dest" >&2
                return 1
            }
        fi
    fi

    value=$(_security_stat_identity "$log_dir") || return 1
    [[ "$value" = "${desired_dir_uid}|${desired_log_gid}|750" ]] || needs_change=y
    metadata_paths+=("$log_dir")
    metadata_values+=("$value")

    for file in "${log_files[@]}"; do
        metadata_paths+=("$file")
        if [[ -e "$file" ]]; then
            value=$(_security_stat_identity "$file") || return 1
            metadata_values+=("$value")
            [[ "$value" = "${desired_log_uid}|${desired_log_gid}|640" ]] || needs_change=y
        else
            metadata_values+=(ABSENT)
            needs_change=y
        fi
    done

    if [[ ! -f "$rotate_dest" ]] || ! cmp -s -- "$rotate_template" "$rotate_dest"; then
        needs_change=y
    elif [[ $(_security_stat_identity "$rotate_dest") != "${desired_rotate_uid}|${desired_rotate_gid}|644" ]]; then
        needs_change=y
    fi
    (( ${#overlap_files[@]} == 0 )) || needs_change=y

    if [[ "$needs_change" = n ]]; then
        printf 'Service logs and 365-day rotation are already current.\n'
        return 0
    fi

    mkdir -p "${LNMP_BACKUP_ROOT:-/var/backups/lnmp}" || return 1
    backup_dir=$(mktemp -d "${LNMP_BACKUP_ROOT:-/var/backups/lnmp}/$(date +%Y%m%d%H%M%S)-service-logs-XXXXXX") \
        || return 1
    chmod 0700 "$backup_dir"
    : > "${backup_dir}/manifest"
    chmod 0600 "${backup_dir}/manifest"

    policy_targets+=("$rotate_dest")
    if [[ -e "$rotate_dest" ]]; then
        backup_file="${backup_dir}/policy-0"
        cp -p -- "$rotate_dest" "$backup_file" || return 1
        policy_backups+=("$backup_file")
    else
        policy_backups+=(ABSENT)
    fi
    printf '%s\t%s\n' "${policy_backups[0]}" "$rotate_dest" >> "${backup_dir}/manifest"

    for file in "${overlap_files[@]}"; do
        backup_file="${backup_dir}/policy-${#policy_targets[@]}"
        cp -p -- "$file" "$backup_file" || return 1
        policy_targets+=("$file")
        policy_backups+=("$backup_file")
        printf '%s\t%s\n' "$backup_file" "$file" >> "${backup_dir}/manifest"
    done
    for index in "${!metadata_paths[@]}"; do
        printf 'metadata\t%s\t%s\n' "${metadata_values[$index]}" "${metadata_paths[$index]}" \
            >> "${backup_dir}/manifest"
    done

    chown "${desired_dir_uid}:${desired_log_gid}" "$log_dir" \
        && chmod 0750 "$log_dir" || apply_failed=1
    if (( apply_failed == 0 )); then
        for file in "${log_files[@]}"; do
            if [[ ! -e "$file" ]] && ! : > "$file"; then
                apply_failed=1
                break
            fi
            if ! chown "${desired_log_uid}:${desired_log_gid}" "$file" \
                    || ! chmod 0640 "$file"; then
                apply_failed=1
                break
            fi
        done
    fi
    if (( apply_failed == 0 )) \
            && ! install -o "$desired_rotate_uid" -g "$desired_rotate_gid" -m 0644 \
                "$rotate_template" "$rotate_dest"; then
        apply_failed=1
    fi
    if (( apply_failed == 0 )); then
        for file in "${overlap_files[@]}"; do
            if ! rm -f -- "$file"; then
                apply_failed=1
                break
            fi
        done
    fi
    if (( apply_failed == 0 )); then
        if ! "$rotate_bin" --debug "$rotate_conf" \
                > "${backup_dir}/logrotate-debug.log" 2>&1; then
            cat "${backup_dir}/logrotate-debug.log" >&2
            apply_failed=1
        fi
        chmod 0600 "${backup_dir}/logrotate-debug.log"
    fi
    if (( apply_failed != 0 )); then
        _restore_service_log_state "$backup_dir" \
            "${#policy_targets[@]}" "${policy_targets[@]}" "${policy_backups[@]}" \
            "${#metadata_paths[@]}" "${metadata_paths[@]}" "${metadata_values[@]}" || true
        return 1
    fi

    printf 'completed\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'Service log permissions and 365-day rotation updated.\n'
    printf 'Backup: %s\n' "$backup_dir"
}

security_service_logs() {
    check_root
    _repair_service_logs
}

_php_security_baseline_enabled() {
    local php_bin="$1" php_fpm_bin="$2"

    # shellcheck disable=SC2016
    "$php_bin" -r '
        if (ini_get("session.upload_progress.enabled") !== "0"
            || ini_get("zend.exception_ignore_args") !== "1") {
            exit(1);
        }
        try {
            (static function ($secret): void {
                throw new Exception("lnmp privacy probe");
            })("LNMP_PRIVATE_ARGUMENT");
        } catch (Throwable $exception) {
            foreach ($exception->getTrace() as $frame) {
                if (array_key_exists("args", $frame)) {
                    exit(1);
                }
            }
        }
    ' >/dev/null 2>&1 \
        && "$php_fpm_bin" -i 2>/dev/null \
            | awk -F ' => ' '
                $1 == "session.upload_progress.enabled" \
                    && (tolower($2) == "off" || $2 == "0") { upload = 1 }
                $1 == "zend.exception_ignore_args" && $2 == "On" { privacy = 1 }
                END { exit upload && privacy ? 0 : 1 }
            '
}

_restore_php_security_baseline() {
    local target="$1" backup_file="$2" backup_dir="$3"
    local systemctl_bin="$4" php_fpm_service="$5"

    if [[ "$backup_file" = ABSENT ]]; then
        rm -f -- "$target"
    else
        cp -p -- "$backup_file" "$target"
    fi
    "$systemctl_bin" reload "$php_fpm_service" >/dev/null 2>&1 || true
    printf 'rolled-back\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'PHP security baseline change rolled back. Backup: %s\n' "$backup_dir" >&2
}

_repair_php_security_baseline() {
    local php_bin="${LNMP_PHP_BIN:-/usr/local/php/bin/php}"
    local php_fpm_bin="${LNMP_PHP_FPM_BIN:-/usr/local/php/sbin/php-fpm}"
    local target="${LNMP_PHP_SECURITY_INI:-}" scan_dir
    local systemctl_bin="${LNMP_SYSTEMCTL_BIN:-systemctl}"
    local php_fpm_service="${LNMP_PHP_FPM_SERVICE:-php-fpm}"
    local backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"
    local target_owner="${LNMP_PHP_SECURITY_OWNER:-root}"
    local target_group="${LNMP_PHP_SECURITY_GROUP:-root}"
    local target_uid target_gid temp backup_dir backup_file=ABSENT

    [[ -x "$php_bin" && -x "$php_fpm_bin" ]] || {
        printf 'PHP CLI or PHP-FPM binary is unavailable.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    if [[ -z "$target" ]]; then
        scan_dir=$("$php_bin" -r 'echo PHP_CONFIG_FILE_SCAN_DIR;' 2>/dev/null) || {
            printf 'Cannot determine the effective PHP scan directory.\n' >&2
            return "$EX_UNAVAILABLE"
        }
        [[ "$scan_dir" = /* ]] || {
            printf 'PHP scan directory must be absolute.\n' >&2
            return "$EX_UNAVAILABLE"
        }
        target="${scan_dir}/99-lnmp-security.ini"
    fi
    [[ -d "$(dirname "$target")" && ! -L "$(dirname "$target")" ]] || {
        printf 'PHP scan directory is unavailable: %s\n' "$(dirname "$target")" >&2
        return "$EX_UNAVAILABLE"
    }
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" && ! -L "$target" ]] || {
            printf 'PHP security overlay must be a regular, non-symlink file: %s\n' "$target" >&2
            return 1
        }
    fi
    "$systemctl_bin" is-active --quiet "$php_fpm_service" || {
        printf 'PHP-FPM is not active; refusing configuration mutation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$php_fpm_bin" -t >/dev/null 2>&1 || {
        printf 'Existing PHP-FPM configuration is invalid; refusing mutation.\n' >&2
        return 1
    }

    if _php_security_baseline_enabled "$php_bin" "$php_fpm_bin"; then
        printf 'PHP security baseline is already current.\n'
        return 0
    fi

    target_uid=$(_security_resolve_uid "$target_owner") || return "$EX_UNAVAILABLE"
    target_gid=$(_security_resolve_gid "$target_group") || return "$EX_UNAVAILABLE"
    temp=$(mktemp "$(dirname "$target")/.99-lnmp-security.XXXXXX") || return 1
    if [[ -f "$target" ]]; then
        awk '
            !/^[[:space:]]*session\.upload_progress\.enabled[[:space:]]*=/ \
                && !/^[[:space:]]*zend\.exception_ignore_args[[:space:]]*=/
        ' "$target" > "$temp" || {
            rm -f -- "$temp"
            return 1
        }
    fi
    if [[ -s "$temp" ]]; then
        printf '\n' >> "$temp"
    fi
    cat >> "$temp" <<'EOF'
; Defense in depth for session upload handling. Supported PHP targets contain
; the complete CVE-2026-115560 fix, but upload-progress remains disabled.
session.upload_progress.enabled=0

; Keep function arguments, including credentials and tokens, out of production
; exception traces. Exception messages and call locations remain available.
zend.exception_ignore_args=On
EOF

    mkdir -p "$backup_root" || {
        rm -f -- "$temp"
        return 1
    }
    backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-php-security-baseline-XXXXXX") \
        || {
            rm -f -- "$temp"
            return 1
        }
    chmod 0700 "$backup_dir"
    if [[ -f "$target" ]]; then
        backup_file="${backup_dir}/99-lnmp-security.ini"
        cp -p -- "$target" "$backup_file" || {
            rm -f -- "$temp"
            return 1
        }
    fi
    printf '%s\t%s\n' "$backup_file" "$target" > "${backup_dir}/manifest"
    chmod 0600 "${backup_dir}/manifest"

    if ! install -o "$target_uid" -g "$target_gid" -m 0644 "$temp" "$target"; then
        rm -f -- "$temp"
        _restore_php_security_baseline "$target" "$backup_file" "$backup_dir" \
            "$systemctl_bin" "$php_fpm_service"
        return 1
    fi
    rm -f -- "$temp"

    if "$php_fpm_bin" -t >/dev/null 2>&1 \
            && "$systemctl_bin" reload "$php_fpm_service" \
            && "$systemctl_bin" is-active --quiet "$php_fpm_service" \
            && _php_security_baseline_enabled "$php_bin" "$php_fpm_bin"; then
        printf 'completed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        printf 'PHP security baseline enabled.\n'
        printf 'Backup: %s\n' "$backup_dir"
        return 0
    fi

    _restore_php_security_baseline "$target" "$backup_file" "$backup_dir" \
        "$systemctl_bin" "$php_fpm_service"
    return 1
}

_php_opcache_effective() {
    local php_bin="$1" php_fpm_bin="$2"
    local memory_mb="$3" interned_mb="$4" max_files="$5"

    "$php_bin" -r '
        $expected = array_slice($argv, 1);
        $actual = [
            ini_get("opcache.enable"),
            ini_get("opcache.enable_cli"),
            ini_get("opcache.memory_consumption"),
            ini_get("opcache.interned_strings_buffer"),
            ini_get("opcache.max_accelerated_files"),
            ini_get("opcache.validate_timestamps"),
            ini_get("opcache.revalidate_freq"),
            ini_get("opcache.save_comments"),
            ini_get("opcache.jit"),
            ini_get("opcache.jit_buffer_size"),
        ];
        exit(function_exists("opcache_get_status") && $actual === $expected ? 0 : 1);
    ' -- 1 0 "$memory_mb" "$interned_mb" "$max_files" 1 60 1 disable 0 \
        >/dev/null 2>&1 \
        && "$php_fpm_bin" -i 2>/dev/null \
            | awk -F ' => ' \
                -v memory="$memory_mb" -v interned="$interned_mb" \
                -v files="$max_files" '
                    $1 == "opcache.enable" \
                        && ($2 == "On" || $2 == "1") { enabled = 1 }
                    $1 == "opcache.memory_consumption" \
                        && $2 == memory { memory_ok = 1 }
                    $1 == "opcache.interned_strings_buffer" \
                        && $2 == interned { interned_ok = 1 }
                    $1 == "opcache.max_accelerated_files" \
                        && $2 == files { files_ok = 1 }
                    $1 == "opcache.validate_timestamps" \
                        && ($2 == "On" || $2 == "1") { timestamps = 1 }
                    $1 == "opcache.revalidate_freq" && $2 == "60" { revalidate = 1 }
                    $1 == "opcache.save_comments" \
                        && ($2 == "On" || $2 == "1") { comments = 1 }
                    $1 == "opcache.jit" \
                        && ($2 == "disable" || $2 == "no value") { jit = 1 }
                    $1 == "opcache.jit_buffer_size" && $2 == "0" { jit_buffer = 1 }
                    END {
                        exit enabled && memory_ok && interned_ok && files_ok \
                            && timestamps && revalidate && comments && jit \
                            && jit_buffer ? 0 : 1
                    }
                '
}

_php_opcache_find_conflicts() {
    local scan_dir="$1" target="$2" file found=0

    while IFS= read -r -d '' file; do
        [[ "$file" = "$target" ]] && continue
        if grep -Eq \
            '^[[:space:]]*(zend_extension[[:space:]]*=[[:space:]]*"?([^"[:space:];]*/)?opcache(\.so)?"?|opcache\.[A-Za-z0-9_.]+[[:space:]]*=)' \
            "$file"; then
            printf 'Conflicting OPcache directive outside the managed file: %s\n' \
                "$file" >&2
            found=1
        fi
    done < <(find "$scan_dir" -maxdepth 1 -name '*.ini' -print0)
    (( found == 0 ))
}

_restore_php_opcache() {
    local target="$1" backup_file="$2" backup_dir="$3"
    local php_fpm_bin="$4" systemctl_bin="$5" php_fpm_service="$6"
    local status=rolled-back restore_temp=''

    if [[ "$backup_file" = ABSENT ]]; then
        rm -f -- "$target" || status=rollback-failed
    else
        restore_temp=$(mktemp "${target}.rollback.XXXXXX") \
            || status=rollback-failed
        if [[ "$status" = rolled-back ]] \
                && { ! cp -p -- "$backup_file" "$restore_temp" \
                    || ! mv -f -- "$restore_temp" "$target"; }; then
            status=rollback-failed
        fi
        [[ -z "$restore_temp" || ! -e "$restore_temp" ]] \
            || rm -f -- "$restore_temp"
    fi
    if [[ "$status" != rolled-back ]] \
            || ! "$php_fpm_bin" -t >/dev/null 2>&1 \
            || ! "$systemctl_bin" reload "$php_fpm_service" >/dev/null 2>&1 \
            || ! "$systemctl_bin" is-active --quiet "$php_fpm_service"; then
        status=rollback-failed
    fi
    printf '%s\n' "$status" > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'PHP OPcache change %s. Backup: %s\n' "$status" "$backup_dir" >&2
    [[ "$status" = rolled-back ]]
}

_repair_php_opcache() (
    local php_bin="${LNMP_PHP_BIN:-/usr/local/php/bin/php}"
    local php_fpm_bin="${LNMP_PHP_FPM_BIN:-/usr/local/php/sbin/php-fpm}"
    local systemctl_bin="${LNMP_SYSTEMCTL_BIN:-systemctl}"
    local php_fpm_service="${LNMP_PHP_FPM_SERVICE:-php-fpm}"
    local backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"
    local scan_dir="${LNMP_PHP_OPCACHE_SCAN_DIR:-}" target="${LNMP_PHP_OPCACHE_INI:-}"
    local target_owner="${LNMP_PHP_OPCACHE_OWNER:-root}"
    local target_group="${LNMP_PHP_OPCACHE_GROUP:-root}"
    local ram_mb="${LNMP_OPCACHE_RAM_MB:-}" memory_mb interned_mb max_files
    local target_uid target_gid temp='' backup_dir='' backup_file=ABSENT
    local transaction_started=0 committed=0

    _php_opcache_signal() {
        trap - HUP INT TERM
        if (( transaction_started != 0 && committed == 0 )); then
            _restore_php_opcache "$target" "$backup_file" "$backup_dir" \
                "$php_fpm_bin" "$systemctl_bin" "$php_fpm_service" || true
        fi
        [[ -z "$temp" ]] || rm -f -- "$temp"
        exit 130
    }
    trap _php_opcache_signal HUP INT TERM

    [[ -x "$php_bin" && -x "$php_fpm_bin" ]] || {
        printf 'PHP CLI or PHP-FPM binary is unavailable.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    if [[ -z "$scan_dir" ]]; then
        scan_dir=$("$php_bin" -r 'echo PHP_CONFIG_FILE_SCAN_DIR;' 2>/dev/null) || {
            printf 'Cannot determine the effective PHP scan directory.\n' >&2
            return "$EX_UNAVAILABLE"
        }
    fi
    [[ "$scan_dir" = /* && -d "$scan_dir" && ! -L "$scan_dir" ]] || {
        printf 'PHP scan directory is unavailable: %s\n' "$scan_dir" >&2
        return "$EX_UNAVAILABLE"
    }
    [[ -n "$target" ]] || target="${scan_dir}/opcache.ini"
    [[ "$(dirname "$target")" = "$scan_dir" ]] || {
        printf 'Managed OPcache file must be directly inside the effective scan directory.\n' >&2
        return "$EX_USAGE"
    }
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" && ! -L "$target" ]] || {
            printf 'Managed OPcache file must be a regular, non-symlink file: %s\n' \
                "$target" >&2
            return 1
        }
    fi
    _php_opcache_find_conflicts "$scan_dir" "$target" || return "$EX_USAGE"
    [[ -n "$ram_mb" ]] || ram_mb=$(_php_memory_mb)
    read -r memory_mb interned_mb max_files < <(_php_opcache_profile "$ram_mb") \
        || return "$EX_USAGE"
    "$systemctl_bin" is-active --quiet "$php_fpm_service" || {
        printf 'PHP-FPM is not active; refusing OPcache mutation.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    "$php_fpm_bin" -t >/dev/null 2>&1 || {
        printf 'Existing PHP-FPM configuration is invalid; refusing OPcache mutation.\n' >&2
        return 1
    }

    temp=$(mktemp "${scan_dir}/.opcache.XXXXXX") || return 1
    _render_php_opcache_config "$ram_mb" > "$temp" || {
        rm -f -- "$temp"
        return 1
    }
    if [[ -f "$target" ]] && cmp -s "$temp" "$target" \
            && _php_opcache_effective "$php_bin" "$php_fpm_bin" \
                "$memory_mb" "$interned_mb" "$max_files"; then
        rm -f -- "$temp"
        temp=''
        printf 'PHP OPcache profile is already current: RAM=%s MiB, cache=%s MiB, interned=%s MiB, files=%s.\n' \
            "$ram_mb" "$memory_mb" "$interned_mb" "$max_files"
        return 0
    fi

    target_uid=$(_security_resolve_uid "$target_owner") || {
        rm -f -- "$temp"
        return "$EX_UNAVAILABLE"
    }
    target_gid=$(_security_resolve_gid "$target_group") || {
        rm -f -- "$temp"
        return "$EX_UNAVAILABLE"
    }
    mkdir -p "$backup_root" || {
        rm -f -- "$temp"
        return 1
    }
    backup_dir=$(mktemp -d "${backup_root}/$(date +%Y%m%d%H%M%S)-php-opcache-XXXXXX") \
        || {
            rm -f -- "$temp"
            return 1
        }
    chmod 0700 "$backup_dir"
    if [[ -f "$target" ]]; then
        backup_file="${backup_dir}/opcache.ini"
        cp -p -- "$target" "$backup_file" || return 1
    fi
    printf '%s\t%s\n' "$backup_file" "$target" > "${backup_dir}/manifest"
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/manifest" "${backup_dir}/status"

    if [[ "$backup_file" = ABSENT ]]; then
        [[ ! -e "$target" && ! -L "$target" ]] || {
            printf 'Managed OPcache file changed before commit; retry the repair.\n' >&2
            rm -f -- "$temp"
            printf 'aborted\n' > "${backup_dir}/status"
            return "$EX_TEMPFAIL"
        }
    elif ! cmp -s -- "$target" "$backup_file"; then
        printf 'Managed OPcache file changed before commit; retry the repair.\n' >&2
        rm -f -- "$temp"
        printf 'aborted\n' > "${backup_dir}/status"
        return "$EX_TEMPFAIL"
    fi

    transaction_started=1
    if ! chown "${target_uid}:${target_gid}" "$temp" \
            || ! chmod 0644 "$temp" \
            || ! mv -f -- "$temp" "$target"; then
        [[ ! -e "$temp" ]] || rm -f -- "$temp"
        temp=''
        _restore_php_opcache "$target" "$backup_file" "$backup_dir" \
            "$php_fpm_bin" "$systemctl_bin" "$php_fpm_service" || true
        return 1
    fi
    temp=''

    if "$php_fpm_bin" -t >/dev/null 2>&1 \
            && "$systemctl_bin" reload "$php_fpm_service" \
            && "$systemctl_bin" is-active --quiet "$php_fpm_service" \
            && _php_opcache_effective "$php_bin" "$php_fpm_bin" \
                "$memory_mb" "$interned_mb" "$max_files"; then
        printf 'completed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        committed=1
        transaction_started=0
        trap - HUP INT TERM
        printf 'PHP OPcache profile updated: RAM=%s MiB, cache=%s MiB, interned=%s MiB, files=%s.\n' \
            "$ram_mb" "$memory_mb" "$interned_mb" "$max_files"
        printf 'Backup: %s\n' "$backup_dir"
        return 0
    fi

    _restore_php_opcache "$target" "$backup_file" "$backup_dir" \
        "$php_fpm_bin" "$systemctl_bin" "$php_fpm_service" || true
    transaction_started=0
    trap - HUP INT TERM
    return 1
)

security_php_opcache() {
    check_root
    _repair_php_opcache
}

security_php_baseline() {
    check_root
    _repair_php_security_baseline
}

security_php_exception_privacy() {
    security_php_baseline
}

_rewrite_wordpress_hardening_file() {
    local source_file="$1" output_file="$2"

    awk '
        function emit_hardening() {
            print "# BEGIN LNMP WORDPRESS HARDENING"
            print "# Hide standard plugin discovery entry points without blocking public assets."
            print "if ($uri = /wp-content/plugins) { return 404; }"
            print "if ($uri = /wp-content/plugins/) { return 404; }"
            print "if ($uri ~* ^/wp-content/plugins/[^/]+/readme\\.txt$) { return 404; }"
            print "# Never serve or execute PHP-family files, or PATH_INFO under them, from uploads."
            print "if ($uri ~* ^/wp-content/uploads/.*\\.(php[0-9]*|phtml|phar|pht|phps)(/|$)) { return 404; }"
            print "# END LNMP WORDPRESS HARDENING"
        }

        {
            marker = $0
            sub(/^[[:space:]]*/, "", marker)
            sub(/[[:space:]]*$/, "", marker)
        }

        marker == "# BEGIN LNMP WORDPRESS HARDENING" {
            if (seen_begin || in_managed) {
                malformed = 1
                exit
            }
            seen_begin = 1
            in_managed = 1
            next
        }

        marker == "# END LNMP WORDPRESS HARDENING" {
            if (!in_managed || seen_end) {
                malformed = 1
                exit
            }
            seen_end = 1
            in_managed = 0
            next
        }

        !in_managed {
            body[++body_count] = $0
        }

        END {
            if (malformed || in_managed || seen_begin != seen_end) {
                exit 2
            }
            emit_hardening()
            if (body_count > 0 && body[1] != "") {
                print ""
            }
            for (i = 1; i <= body_count; i++) {
                print body[i]
            }
        }
    ' "$source_file" > "$output_file"
}

_wordpress_hardening_path_identity() {
    local path="$1"

    stat -c '%d|%i' "$path" 2>/dev/null \
        || stat -f '%d|%i' "$path"
}

_restore_wordpress_hardening() {
    local nginx_bin="$1" systemctl_bin="$2" nginx_service="$3"
    local backup_file="$4" applied_file="$5" target="$6" backup_dir="$7"
    local target_dir restore_temp='' displaced='' concurrent_location=''

    target_dir=$(dirname "$target")
    if ! restore_temp=$(mktemp "${target_dir}/.wordpress-hardening-rollback.XXXXXX") \
            || ! cp -p -- "$backup_file" "$restore_temp"; then
        rm -f -- "$restore_temp"
        printf 'rollback-failed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        return 1
    fi
    displaced=$(mktemp "${target_dir}/.wordpress-hardening-displaced.XXXXXX") || {
        rm -f -- "$restore_temp"
        printf 'rollback-failed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        return 1
    }
    rm -f -- "$displaced"

    if [[ -e "$target" || -L "$target" ]]; then
        if ! mv -- "$target" "$displaced"; then
            rm -f -- "$restore_temp" "$displaced"
            printf 'WordPress hardening rollback could not retain the active path. Backup: %s\n' \
                "$backup_dir" >&2
            printf 'rollback-failed\n' > "${backup_dir}/status"
            chmod 0600 "${backup_dir}/status"
            return 1
        fi
        if [[ ! -f "$displaced" || -L "$displaced" ]] \
                || { ! cmp -s -- "$applied_file" "$displaced" \
                    && ! cmp -s -- "$backup_file" "$displaced"; }; then
            concurrent_location="$displaced"
            if ln -P -- "$displaced" "$target" 2>/dev/null; then
                rm -f -- "$displaced"
                concurrent_location="$target"
            fi
            rm -f -- "$restore_temp"
            printf 'WordPress hardening rollback retained a concurrent path at %s. Backup: %s\n' \
                "$concurrent_location" "$backup_dir" >&2
            printf 'rollback-failed\n' > "${backup_dir}/status"
            chmod 0600 "${backup_dir}/status"
            return 1
        fi
    else
        displaced=''
    fi
    if ! ln -- "$restore_temp" "$target"; then
        rm -f -- "$restore_temp"
        printf 'WordPress hardening rollback preserved a concurrent replacement; prior path: %s. Backup: %s\n' \
            "${displaced:-none}" "$backup_dir" >&2
        printf 'rollback-failed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        return 1
    fi
    rm -f -- "$restore_temp"

    if ! "$nginx_bin" -t >/dev/null 2>&1 \
            || ! nginx_reload_wait "$systemctl_bin" "$nginx_service"; then
        printf 'WordPress hardening rollback health check failed; prior path: %s. Backup: %s\n' \
            "$displaced" "$backup_dir" >&2
        printf 'rollback-failed\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        return 1
    fi

    [[ -z "$displaced" ]] || rm -f -- "$displaced"
    printf 'rolled-back\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    printf 'WordPress hardening change rolled back. Backup: %s\n' "$backup_dir" >&2
}

_repair_wordpress_hardening() {
    local conf_dir="${LNMP_NGINX_CONF_DIR:-/usr/local/nginx/conf}"
    local nginx_bin="${LNMP_NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
    local systemctl_bin="${LNMP_SYSTEMCTL_BIN:-systemctl}"
    local nginx_service="${LNMP_NGINX_SERVICE:-nginx}"
    local backup_root="${LNMP_BACKUP_ROOT:-/var/backups/lnmp}"
    local target="${conf_dir}/rewrite/wordpress.conf"
    local target_dir lock_file parent_identity parent_uid parent_mode lock_identity lock_uid lock_mode
    local target_identity='' current_identity='' target_metadata='' current_metadata=''
    local target_uid target_mode backup_parent backup_identity backup_uid backup_mode
    local snapshot='' rendered='' staged='' commit_displaced='' backup_dir='' backup_file='' applied_file=''
    local transaction_started=0 committed=0 result=0
    local previous_exit previous_int previous_term

    previous_exit=$(trap -p EXIT)
    previous_int=$(trap -p INT)
    previous_term=$(trap -p TERM)

    _wordpress_hardening_cleanup() {
        [[ -z "$snapshot" ]] || rm -f -- "$snapshot"
        [[ -z "$rendered" ]] || rm -f -- "$rendered"
        [[ -z "$staged" ]] || rm -f -- "$staged"
        if [[ -n "$commit_displaced" && -e "$commit_displaced" \
                && -n "$backup_file" && -f "$target" && ! -L "$target" ]] \
                && cmp -s -- "$commit_displaced" "$backup_file" \
                && cmp -s -- "$target" "$backup_file"; then
            rm -f -- "$commit_displaced"
            commit_displaced=''
        fi
        if [[ -n "$backup_dir" && $transaction_started -eq 0 \
                && $committed -eq 0 && ! -f "${backup_dir}/status" ]]; then
            rm -rf -- "$backup_dir"
            backup_dir=''
        fi
    }
    _wordpress_hardening_restore_traps() {
        trap - EXIT INT TERM
        # shellcheck disable=SC2294
        [[ -z "$previous_exit" ]] || eval "$previous_exit"
        [[ -z "$previous_int" ]] || eval "$previous_int"
        [[ -z "$previous_term" ]] || eval "$previous_term"
    }


    _wordpress_hardening_exit() {
        local exit_code=$?
        trap - EXIT INT TERM
        trap '' INT TERM
        if (( transaction_started != 0 )) \
                && (( committed == 0 || exit_code != 0 )); then
            _restore_wordpress_hardening "$nginx_bin" "$systemctl_bin" \
                "$nginx_service" "$backup_file" "$applied_file" "$target" "$backup_dir" \
                || exit_code=$EX_TEMPFAIL
        fi
        _wordpress_hardening_cleanup
        exec 9>&-
        _wordpress_hardening_restore_traps
        exit "$exit_code"
    }
    trap _wordpress_hardening_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    while :; do
        if [[ ! -x "$nginx_bin" ]]; then
            printf 'Nginx binary is unavailable: %s\n' "$nginx_bin" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        target_dir=$(dirname "$target")
        if [[ ! -d "$target_dir" || -L "$target_dir" ]]; then
            printf 'WordPress rewrite directory must be a regular directory: %s\n' \
                "$target_dir" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        parent_identity=$(_security_stat_identity "$target_dir") || {
            result=$EX_UNAVAILABLE
            break
        }
        IFS='|' read -r parent_uid _ parent_mode <<< "$parent_identity"
        if [[ "$parent_uid" != "$(id -u)" ]] \
                || (( (8#$parent_mode & 0022) != 0 )); then
            printf 'WordPress rewrite directory has unsafe ownership or permissions: %s\n' \
                "$target_dir" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        if [[ ! -f "$target" || -L "$target" ]]; then
            printf 'WordPress rewrite configuration must be a regular, non-symlink file: %s\n' \
                "$target" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        target_metadata=$(_security_stat_identity "$target") || {
            result=$EX_UNAVAILABLE
            break
        }
        IFS='|' read -r target_uid _ target_mode <<< "$target_metadata"
        if [[ "$target_uid" != "$(id -u)" ]] \
                || (( (8#$target_mode & 0022) != 0 )); then
            printf 'WordPress rewrite file has unsafe ownership or permissions: %s\n' \
                "$target" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        if ! command -v flock >/dev/null 2>&1; then
            printf 'flock is required to serialize WordPress hardening repair.\n' >&2
            result=$EX_UNAVAILABLE
            break
        fi
        lock_file="${target_dir}/.lnmp-wordpress-hardening.lock"
        if [[ -e "$lock_file" || -L "$lock_file" ]]; then
            if [[ ! -f "$lock_file" || -L "$lock_file" ]]; then
                printf 'WordPress hardening lock must be a regular file: %s\n' \
                    "$lock_file" >&2
                result=$EX_UNAVAILABLE
                break
            fi
            lock_identity=$(_security_stat_identity "$lock_file") || {
                result=$EX_UNAVAILABLE
                break
            }
            IFS='|' read -r lock_uid _ lock_mode <<< "$lock_identity"
            if [[ "$lock_uid" != "$(id -u)" ]] \
                    || (( (8#$lock_mode & 0022) != 0 )); then
                printf 'WordPress hardening lock has unsafe ownership or permissions: %s\n' \
                    "$lock_file" >&2
                result=$EX_UNAVAILABLE
                break
            fi
        else
            if ! : > "$lock_file" || ! chmod 0600 "$lock_file"; then
                result=1
                break
            fi
        fi
        exec 9>"$lock_file" || {
            result=1
            break
        }
        if ! flock -n 9; then
            printf 'Another WordPress hardening repair is already running.\n' >&2
            result=$EX_TEMPFAIL
            break
        fi
        if ! "$systemctl_bin" is-active --quiet "$nginx_service"; then
            printf 'Nginx service is not active; refusing configuration mutation.\n' >&2
            result=$EX_UNAVAILABLE
            break
        fi
        if ! "$nginx_bin" -t >/dev/null 2>&1; then
            printf 'Existing Nginx configuration is invalid; refusing configuration mutation.\n' >&2
            result=1
            break
        fi

        target_identity=$(_wordpress_hardening_path_identity "$target") || {
            result=1
            break
        }
        snapshot=$(mktemp "${target_dir}/.wordpress-hardening-source.XXXXXX") || {
            result=1
            break
        }
        if ! cp -pP -- "$target" "$snapshot" \
                || [[ ! -f "$snapshot" || -L "$snapshot" ]]; then
            printf 'Cannot snapshot the WordPress rewrite safely: %s\n' "$target" >&2
            result=1
            break
        fi
        current_identity=$(_wordpress_hardening_path_identity "$target") || {
            result=1
            break
        }
        current_metadata=$(_security_stat_identity "$target") || {
            result=1
            break
        }
        if [[ "$current_identity" != "$target_identity" ]] \
                || [[ "$current_metadata" != "$target_metadata" ]] \
                || ! cmp -s -- "$target" "$snapshot"; then
            printf 'WordPress rewrite changed during preflight; retry the repair.\n' >&2
            result=$EX_TEMPFAIL
            break
        fi

        rendered=$(mktemp "${target_dir}/.wordpress-hardening-rendered.XXXXXX") || {
            result=1
            break
        }
        if ! _rewrite_wordpress_hardening_file "$snapshot" "$rendered"; then
            printf 'Cannot safely reconcile WordPress hardening markers: %s\n' "$target" >&2
            result=1
            break
        fi
        if cmp -s -- "$snapshot" "$rendered"; then
            printf 'WordPress plugin discovery hardening is already current.\n'
            break
        fi

        backup_parent=$(dirname "$backup_root")
        if [[ "$backup_root" != /* ]] \
                || [[ ! -d "$backup_parent" || -L "$backup_parent" ]]; then
            printf 'WordPress hardening backup parent is unavailable: %s\n' \
                "$backup_parent" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        backup_identity=$(_security_stat_identity "$backup_parent") || {
            result=$EX_UNAVAILABLE
            break
        }
        IFS='|' read -r backup_uid _ backup_mode <<< "$backup_identity"
        if [[ "$backup_uid" != "$(id -u)" ]] \
                || (( (8#$backup_mode & 0022) != 0 )); then
            printf 'WordPress hardening backup parent has unsafe ownership or permissions: %s\n' \
                "$backup_parent" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        if [[ -e "$backup_root" || -L "$backup_root" ]]; then
            if [[ ! -d "$backup_root" || -L "$backup_root" ]]; then
                printf 'WordPress hardening backup root must be a regular directory: %s\n' \
                    "$backup_root" >&2
                result=$EX_UNAVAILABLE
                break
            fi
        elif ! mkdir -- "$backup_root" || ! chmod 0700 "$backup_root"; then
            result=1
            break
        fi
        backup_identity=$(_security_stat_identity "$backup_root") || {
            result=$EX_UNAVAILABLE
            break
        }
        IFS='|' read -r backup_uid _ backup_mode <<< "$backup_identity"
        if [[ "$backup_uid" != "$(id -u)" ]] \
                || (( (8#$backup_mode & 0022) != 0 )); then
            printf 'WordPress hardening backup root has unsafe ownership or permissions: %s\n' \
                "$backup_root" >&2
            result=$EX_UNAVAILABLE
            break
        fi
        backup_dir=$(mktemp -d \
            "${backup_root}/$(date +%Y%m%d%H%M%S)-nginx-wordpress-hardening-XXXXXX") \
            || {
                result=1
                break
            }
        if ! chmod 0700 "$backup_dir"; then
            result=1
            break
        fi
        backup_file="${backup_dir}/wordpress.conf"
        applied_file="${backup_dir}/wordpress.applied.conf"
        if ! cp -p -- "$snapshot" "$backup_file" \
                || ! printf '%s\t%s\n' "$backup_file" "$target" \
                    > "${backup_dir}/manifest" \
                || ! chmod 0600 "${backup_dir}/manifest"; then
            result=1
            break
        fi

        staged=$(mktemp "${target_dir}/.wordpress-hardening-staged.XXXXXX") || {
            result=1
            break
        }
        if ! cp -p -- "$snapshot" "$staged" \
                || ! cat "$rendered" > "$staged" \
                || ! cp -p -- "$staged" "$applied_file"; then
            result=1
            break
        fi
        current_identity=$(_wordpress_hardening_path_identity "$target") || {
            result=1
            break
        }
        current_metadata=$(_security_stat_identity "$target") || {
            result=1
            break
        }
        if [[ ! -f "$target" || -L "$target" ]] \
                || [[ "$current_identity" != "$target_identity" ]] \
                || [[ "$current_metadata" != "$target_metadata" ]] \
                || ! cmp -s -- "$target" "$snapshot"; then
            printf 'WordPress rewrite changed before commit; retry the repair.\n' >&2
            result=$EX_TEMPFAIL
            break
        fi

        commit_displaced=$(mktemp \
            "${target_dir}/.wordpress-hardening-commit-displaced.XXXXXX") || {
            result=1
            break
        }
        rm -f -- "$commit_displaced"
        transaction_started=1
        if ! mv -- "$target" "$commit_displaced"; then
            result=1
            break
        fi
        current_identity=$(_wordpress_hardening_path_identity "$commit_displaced") || {
            result=1
            break
        }
        current_metadata=$(_security_stat_identity "$commit_displaced") || {
            result=1
            break
        }
        if [[ ! -f "$commit_displaced" || -L "$commit_displaced" ]] \
                || [[ "$current_identity" != "$target_identity" ]] \
                || [[ "$current_metadata" != "$target_metadata" ]] \
                || ! cmp -s -- "$commit_displaced" "$snapshot"; then
            if ln -P -- "$commit_displaced" "$target" 2>/dev/null; then
                rm -f -- "$commit_displaced"
                commit_displaced=''
            fi
            transaction_started=0
            printf 'WordPress rewrite changed during atomic commit; retained path: %s\n' \
                "${commit_displaced:-$target}" >&2
            result=$EX_TEMPFAIL
            break
        fi
        if ! ln -- "$staged" "$target"; then
            transaction_started=0
            printf 'WordPress rewrite received a concurrent replacement; prior path: %s\n' \
                "$commit_displaced" >&2
            result=$EX_TEMPFAIL
            break
        fi
        rm -f -- "$staged" "$commit_displaced"
        staged=''
        commit_displaced=''
        if "$nginx_bin" -t >/dev/null 2>&1 \
                && nginx_reload_wait "$systemctl_bin" "$nginx_service"; then
            printf 'completed\n' > "${backup_dir}/status"
            chmod 0600 "${backup_dir}/status"
            committed=1
            printf 'WordPress plugin discovery hardening updated.\n'
            printf 'Backup: %s\n' "$backup_dir"
            break
        fi
        result=1
        break
    done

    if (( transaction_started != 0 && committed == 0 )); then
        trap '' INT TERM
        _restore_wordpress_hardening "$nginx_bin" "$systemctl_bin" \
            "$nginx_service" "$backup_file" "$applied_file" "$target" "$backup_dir" \
            || result=$EX_TEMPFAIL
        transaction_started=0
    fi
    _wordpress_hardening_cleanup
    exec 9>&-
    _wordpress_hardening_restore_traps
    return "$result"
}

security_wordpress_hardening() {
    check_root
    _repair_wordpress_hardening
}
