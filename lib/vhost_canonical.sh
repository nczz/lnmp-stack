#!/usr/bin/env bash
# lib/vhost_canonical.sh — Canonical-domain rendering and transactional updates.

_VHOST_CANONICAL_BEGIN='# LNMP CANONICAL DOMAIN BEGIN'
_VHOST_CANONICAL_END='# LNMP CANONICAL DOMAIN END'
_VHOST_CANONICAL_REDIRECT_BEGIN='# LNMP CANONICAL REDIRECT BEGIN'
_VHOST_CANONICAL_REDIRECT_END='# LNMP CANONICAL REDIRECT END'

vhost_canonical_domain_from_file() {
    local file="$1"
    [[ -f "$file" && ! -L "$file" ]] || return "$EX_UNAVAILABLE"
    awk -v begin="$_VHOST_CANONICAL_BEGIN" -v end="$_VHOST_CANONICAL_END" '
        function invalid() { malformed = 1; exit }
        $0 == begin {
            if (inside || seen) invalid()
            inside = 1
            seen = 1
            next
        }
        $0 == end {
            if (!inside || canonical == "") invalid()
            inside = 0
            next
        }
        inside && /^# canonical-domain: / {
            if (canonical != "") invalid()
            canonical = substr($0, length("# canonical-domain: ") + 1)
        }
        END {
            if (malformed || inside) exit 2
            if (!seen) exit 1
            if (canonical == "") exit 2
            print canonical
        }
    ' "$file"
}

_vhost_canonical_strip_managed() {
    local source="$1" output="$2"
    awk -v domain_begin="$_VHOST_CANONICAL_BEGIN" \
        -v domain_end="$_VHOST_CANONICAL_END" \
        -v redirect_begin="$_VHOST_CANONICAL_REDIRECT_BEGIN" \
        -v redirect_end="$_VHOST_CANONICAL_REDIRECT_END" '
        function flush_blanks(remaining) {
            remaining = pending_blanks
            while (remaining-- > 0) print ""
            pending_blanks = 0
        }
        $0 == domain_begin {
            if (domain_block || redirect_block) { malformed = 1; exit }
            pending_blanks = 0
            domain_block = 1
            next
        }
        $0 == domain_end {
            if (!domain_block) { malformed = 1; exit }
            domain_block = 0
            drop_following_blanks = 1
            next
        }
        $0 ~ "^[[:space:]]*" redirect_begin "[[:space:]]*$" {
            if (domain_block || redirect_block) { malformed = 1; exit }
            pending_blanks = 0
            redirect_block = 1
            next
        }
        $0 ~ "^[[:space:]]*" redirect_end "[[:space:]]*$" {
            if (!redirect_block) { malformed = 1; exit }
            redirect_block = 0
            drop_following_blanks = 1
            next
        }
        domain_block || redirect_block { next }
        /^[[:space:]]*$/ {
            if (!drop_following_blanks) pending_blanks++
            next
        }
        {
            drop_following_blanks = 0
            flush_blanks()
            print
        }
        END {
            if (malformed || domain_block || redirect_block) exit 2
            if (!drop_following_blanks) flush_blanks()
        }
    ' "$source" > "$output"
}

vhost_canonical_validate_names() {
    local canonical="${1,,}"
    shift
    local name normalized found=0 aliases=0

    [[ -n "$canonical" ]] || return 0
    validate_domain "$canonical"
    (($# > 0)) || die_code "$EX_USAGE" \
        'Canonical-domain policy requires at least one declared server name.'

    for name in "$@"; do
        [[ "$name" != \*.* ]] || die_code "$EX_USAGE" \
            'Canonical-domain policy does not support wildcard server names.'
        validate_domain "$name"
        normalized="${name,,}"
        if [[ "$normalized" = "$canonical" ]]; then
            found=1
        else
            aliases=$((aliases + 1))
        fi
    done
    (( found == 1 )) || die_code "$EX_USAGE" \
        "Canonical domain '${canonical}' must be the primary domain or one of --domains."
    (( aliases > 0 )) || die_code "$EX_USAGE" \
        'Canonical-domain policy requires at least one non-canonical alias.'
}

_vhost_canonical_variable_name() {
    local domain="$1" digest
    digest=$(printf '%s' "${domain,,}" | sha256sum) || return 1
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
    # Keep the Nginx variable below the default variables_hash bucket size.
    # A 96-bit prefix remains collision-resistant for a per-host identifier.
    printf 'lnmp_canonical_%s' "${digest:0:24}"
}

vhost_canonical_render_file() {
    local source="$1" output="$2" canonical="${3,,}"
    local clean names_output variable force_https=n alias regex
    local -a names=() aliases=()

    [[ -f "$source" && ! -L "$source" ]] || {
        printf 'Vhost configuration must be a regular, non-symlink file: %s\n' "$source" >&2
        return "$EX_UNAVAILABLE"
    }
    clean=$(mktemp "${source}.canonical-clean.XXXXXX") || return "$EX_UNAVAILABLE"
    if ! _vhost_canonical_strip_managed "$source" "$clean"; then
        rm -f -- "$clean"
        printf 'Managed canonical-domain markers are malformed: %s\n' "$source" >&2
        return "$EX_USAGE"
    fi

    if [[ -z "$canonical" ]]; then
        cat "$clean" > "$output"
        rm -f -- "$clean"
        return 0
    fi

    names_output=$(vhost_names_from_file "$clean") || {
        local rc=$?
        rm -f -- "$clean"
        return "$rc"
    }
    [[ -n "$names_output" ]] || {
        rm -f -- "$clean"
        printf 'No server_name values found in vhost: %s\n' "$source" >&2
        return "$EX_USAGE"
    }
    mapfile -t names <<< "$names_output"
    vhost_canonical_validate_names "$canonical" "${names[@]}"
    for alias in "${names[@]}"; do
        [[ "${alias,,}" = "$canonical" ]] || aliases+=("${alias,,}")
    done
    variable=$(_vhost_canonical_variable_name "$canonical") || {
        rm -f -- "$clean"
        printf 'Cannot derive the canonical-domain Nginx variable.\n' >&2
        return "$EX_UNAVAILABLE"
    }
    if grep -Eq '^[[:space:]]*return[[:space:]]+301[[:space:]]+https://\$(host|server_name)\$request_uri;[[:space:]]*$' "$clean"; then
        force_https=y
    fi

    {
        printf '%s\n' "$_VHOST_CANONICAL_BEGIN"
        printf '# canonical-domain: %s\n' "$canonical"
        printf 'map "$host:$uri" $%s {\n' "$variable"
        printf '    default 0;\n'
        for alias in "${aliases[@]}"; do
            regex="${alias//./\\.}"
            printf '    ~^%s:/\\.well-known/acme-challenge/ 0;\n' "$regex"
            printf '    ~^%s: 1;\n' "$regex"
        done
        printf '}\n'
        printf '%s\n\n' "$_VHOST_CANONICAL_END"
    } > "$output"

    if ! awk -v variable="$variable" -v canonical="$canonical" \
        -v force_https="$force_https" \
        -v redirect_begin="$_VHOST_CANONICAL_REDIRECT_BEGIN" \
        -v redirect_end="$_VHOST_CANONICAL_REDIRECT_END" '
        function brace_delta(text, copy, opens, closes) {
            copy = text
            opens = gsub(/\{/, "{", copy)
            copy = text
            closes = gsub(/\}/, "}", copy)
            return opens - closes
        }
        function server_start(text) {
            return text ~ /^[[:space:]]*server([[:space:]]*\{[[:space:]]*)?$/
        }
        !in_server && server_start($0) {
            in_server = 1
            depth = 0
            opened = 0
            ssl = 0
            collecting_names = 0
        }
        {
            before_depth = depth
            if (in_server && before_depth == 1 &&
                    $0 ~ /^[[:space:]]*listen[[:space:]]+[^;]*[[:space:]]ssl([[:space:]]|;)/) {
                ssl = 1
            }
            print
            if (in_server && before_depth == 1 &&
                    $0 ~ /^[[:space:]]*server_name([[:space:]]|$)/) {
                collecting_names = 1
            }
            if (in_server && collecting_names && $0 ~ /;/) {
                target_scheme = (ssl || force_https == "y") ? "https" : "$scheme"
                print ""
                print "    " redirect_begin
                print "    if ($" variable ") {"
                print "        return 301 " target_scheme "://" canonical "$request_uri;"
                print "    }"
                print "    " redirect_end
                collecting_names = 0
                inserted++
            }
            if (in_server) {
                delta = brace_delta($0)
                if (delta > 0) opened = 1
                depth += delta
                if (opened && depth == 0) in_server = 0
            }
        }
        END { if (inserted == 0) exit 2 }
    ' "$clean" >> "$output"; then
        rm -f -- "$clean"
        printf 'Cannot render canonical redirects in vhost: %s\n' "$source" >&2
        return "$EX_USAGE"
    fi
    rm -f -- "$clean"
}

vhost_canonical_refresh_file() {
    local file="$1" canonical rendered staged rc
    canonical=$(vhost_canonical_domain_from_file "$file") || {
        rc=$?
        (( rc == 1 )) && return 1
        printf 'Managed canonical-domain metadata is malformed: %s\n' "$file" >&2
        return 2
    }
    rendered=$(mktemp "${file}.canonical-rendered.XXXXXX") || return 2
    if ! vhost_canonical_render_file "$file" "$rendered" "$canonical"; then
        rm -f -- "$rendered"
        return 2
    fi
    if cmp -s -- "$file" "$rendered"; then
        rm -f -- "$rendered"
        return 1
    fi
    staged=$(mktemp "${file}.canonical-staged.XXXXXX") || {
        rm -f -- "$rendered"
        return 2
    }
    cp -p -- "$file" "$staged" || {
        rm -f -- "$rendered" "$staged"
        return 2
    }
    cat "$rendered" > "$staged" || {
        rm -f -- "$rendered" "$staged"
        return 2
    }
    rm -f -- "$rendered"
    mv -- "$staged" "$file" || {
        rm -f -- "$staged"
        return 2
    }
    return 0
}

_vhost_canonical_restore() {
    local backup="$1" target="$2" backup_dir="$3" failed=0
    cp -p -- "$backup" "$target" || failed=1
    if (( failed == 0 )) \
            && "$NGINX_BIN" -t >/dev/null 2>&1 \
            && "$SYSTEMCTL_BIN" reload nginx \
            && "$SYSTEMCTL_BIN" is-active --quiet nginx; then
        printf 'rolled-back\n' > "${backup_dir}/status"
        chmod 0600 "${backup_dir}/status"
        printf 'Canonical-domain update rolled back. Backup: %s\n' "$backup_dir" >&2
        return 0
    fi
    printf 'rollback-failed\n' > "${backup_dir}/status" 2>/dev/null || true
    chmod 0600 "${backup_dir}/status" 2>/dev/null || true
    printf 'Canonical-domain rollback failed. Backup: %s\n' "$backup_dir" >&2
    return 1
}

vhost_canonical_set() (
    local domain="$1" desired="$2" target rendered staged backup_dir backup
    local transaction_started=0 committed=0 rollback_rc=0

    validate_domain "$domain"
    target="${VHOST_DIR}/${domain}.conf"
    [[ -f "$target" && ! -L "$target" ]] || die_code "$EX_USAGE" \
        "Vhost config must be a regular file, not a symlink: ${target}"
    "$SYSTEMCTL_BIN" is-active --quiet nginx || die_code "$EX_UNAVAILABLE" \
        'Nginx service is not active; refusing canonical-domain mutation.'
    "$NGINX_BIN" -t >/dev/null 2>&1 || die_code "$EX_UNAVAILABLE" \
        'Existing Nginx configuration is invalid; refusing canonical-domain mutation.'

    [[ "$desired" = off ]] && desired=''
    [[ -z "$desired" ]] || validate_domain "$desired"
    rendered=$(mktemp "${target}.canonical-rendered.XXXXXX") \
        || die_code "$EX_UNAVAILABLE" 'Cannot stage canonical-domain configuration.'
    vhost_canonical_render_file "$target" "$rendered" "$desired" || {
        local rc=$?
        rm -f -- "$rendered"
        exit "$rc"
    }
    if cmp -s -- "$target" "$rendered"; then
        rm -f -- "$rendered"
        if [[ -n "$desired" ]]; then
            printf 'Vhost %s canonical domain is already %s.\n' "$domain" "${desired,,}"
        else
            printf 'Vhost %s canonical-domain policy is already disabled.\n' "$domain"
        fi
        return 0
    fi

    install -d -m 0700 "$LNMP_BACKUP_ROOT" \
        || die_code "$EX_UNAVAILABLE" 'Cannot create the LNMP backup root.'
    backup_dir=$(mktemp -d \
        "${LNMP_BACKUP_ROOT}/$(date +%Y%m%d%H%M%S)-vhost-canonical-${domain}-XXXXXX") \
        || die_code "$EX_UNAVAILABLE" 'Cannot create a canonical-domain backup.'
    chmod 0700 "$backup_dir"
    backup="${backup_dir}/$(basename "$target")"
    cp -p -- "$target" "$backup" || die_code "$EX_UNAVAILABLE" \
        'Cannot back up the vhost before canonical-domain mutation.'
    printf 'pending\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    staged=$(mktemp "${target}.canonical-staged.XXXXXX") \
        || die_code "$EX_UNAVAILABLE" 'Cannot stage the canonical-domain update.'
    cp -p -- "$target" "$staged"
    cat "$rendered" > "$staged"
    rm -f -- "$rendered"

    # shellcheck disable=SC2329 # Invoked indirectly by EXIT.
    _vhost_canonical_exit() {
        local exit_code=$?
        trap - EXIT
        trap '' INT TERM
        rm -f -- "$rendered" "$staged"
        if (( transaction_started != 0 && committed == 0 )); then
            _vhost_canonical_restore "$backup" "$target" "$backup_dir" \
                || rollback_rc=1
            if (( rollback_rc != 0 && exit_code == 0 )); then
                exit_code=$EX_TEMPFAIL
            fi
        fi
        exit "$exit_code"
    }
    trap _vhost_canonical_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    transaction_started=1
    mv -- "$staged" "$target" || exit "$EX_UNAVAILABLE"
    "$NGINX_BIN" -t >/dev/null 2>&1 \
        && "$SYSTEMCTL_BIN" reload nginx \
        && "$SYSTEMCTL_BIN" is-active --quiet nginx \
        || exit "$EX_TEMPFAIL"
    printf 'completed\n' > "${backup_dir}/status"
    chmod 0600 "${backup_dir}/status"
    committed=1
    if [[ -n "$desired" ]]; then
        printf 'Vhost %s canonical domain: %s\n' "$domain" "${desired,,}"
    else
        printf 'Vhost %s canonical-domain policy disabled.\n' "$domain"
    fi
    printf 'Backup: %s\n' "$backup_dir"
)
