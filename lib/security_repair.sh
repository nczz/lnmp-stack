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

        function inspect_line(line, clean) {
            clean = line
            sub(/^[[:space:]]*/, "", clean)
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
        }

        function flush_location(    i, clean, indent, inserted) {
            inserted = 0
            for (i = 1; i <= buffered; i++) {
                clean = location_lines[i]
                sub(/^[[:space:]]*/, "", clean)
                if (has_fastcgi && !has_guard && !has_guard_include &&
                        !inserted && clean ~ /^fastcgi_pass[[:space:]]/) {
                    match(location_lines[i], /^[[:space:]]*/)
                    indent = substr(location_lines[i], RSTART, RLENGTH)
                    print indent "try_files $uri =404;"
                    inserted = 1
                }
                print location_lines[i]
                delete location_lines[i]
            }
            buffered = 0
            in_location = 0
            opened = 0
            depth = 0
            has_fastcgi = 0
            has_guard = 0
            has_guard_include = 0
        }

        /^[[:space:]]*location[[:space:]]/ && !in_location {
            if ($0 ~ /fastcgi_pass[[:space:]]/) {
                exit 3
            }
            in_location = 1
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
