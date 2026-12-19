#!/usr/bin/env bash
# lib/deps.sh — System dependencies, timezone, environment preparation

install_deps() {
    log_info "Installing system dependencies..."

    wait_apt_lock

    log_info "Updating package index..."
    apt-get update -qq

    # Core packages that work across 22.04 / 24.04 / 26.04
    local pkgs=(
        build-essential gcc g++ make cmake autoconf automake patch
        pkg-config libtool bison re2c
        wget curl ca-certificates gnupg lsb-release iproute2 iputils-ping procps
        libxml2-dev libsqlite3-dev libcurl4-openssl-dev libpcre2-dev libicu-dev
        libpng-dev libjpeg-dev libwebp-dev libavif-dev
        libfreetype-dev libonig-dev libreadline-dev
        libsodium-dev libzip-dev libssl-dev libgd-dev
        libxslt1-dev libgmp-dev libldap2-dev libsasl2-dev libbz2-dev
        libkrb5-dev
        libsystemd-dev libevent-dev libmemcached-dev
        zlib1g-dev liblz4-dev libzstd-dev
        libmagickwand-dev libmagickcore-dev
        libpam0g-dev libnuma-dev numactl
        idn
        cron logrotate tzdata
        vim
    )

    # ncurses: 24.04+ renamed libncurses5-dev → libncurses-dev
    if apt-cache show libncurses-dev &>/dev/null 2>&1; then
        pkgs+=( libncurses-dev )
    else
        pkgs+=( libncurses5-dev )
    fi

    # libaio: 24.04 uses libaio1t64 (time_t transition), earlier uses libaio1
    pkgs+=( libaio-dev )
    if apt-cache show libaio1t64 &>/dev/null 2>&1; then
        pkgs+=( libaio1t64 )
    else
        pkgs+=( libaio1 )
    fi

    # IMAP: as of PHP 8.4 the IMAP extension is unbundled and can no longer be
    # compiled into PHP. It is now installed on demand as a PECL extension
    # (`lnmp addons install imap`), which pulls its own build deps (including
    # libc-client2007e-dev) via lib/extensions.sh. Nothing to do here.

    # Prefer tmux over screen (screen may be removed in future Ubuntu releases)
    if apt-cache show tmux &>/dev/null 2>&1; then
        pkgs+=( tmux )
    else
        pkgs+=( screen )
    fi

    log_info "Installing system packages (this may take a few minutes)..."
    apt-get -y install --no-install-recommends "${pkgs[@]}" 2>&1 | tee -a "$LOG_FILE"

    [[ ${PIPESTATUS[0]} -eq 0 ]] || die "Failed to install dependencies"
    log_ok "Dependencies installed."
}

setup_vim() {
    # Disable vim's mouse integration so terminal text selection / copy-paste
    # works normally over SSH. Vim's defaults.vim is loaded after the system
    # vimrc when no user vimrc exists, so source defaults first, then prevent
    # the later automatic defaults load from overriding `set mouse=`.
    log_info "Configuring vim (disable mouse integration)..."

    local vimrc='/etc/vim/vimrc.local'
    mkdir -p /etc/vim
    if [[ -f "$vimrc" ]] && grep -q 'Managed by lnmp-stack: keep Vim defaults but disable mouse' "$vimrc"; then
        log_info "vim mouse override already present in ${vimrc}, skipping."
    else
        cat >> "$vimrc" <<'EOF'

" Managed by lnmp-stack: keep Vim defaults but disable mouse for SSH copy/paste.
if exists('$VIMRUNTIME') && filereadable($VIMRUNTIME . '/defaults.vim')
  unlet! g:skip_defaults_vim
  execute 'source' fnameescape($VIMRUNTIME . '/defaults.vim')
endif
let g:skip_defaults_vim = 1
set mouse=
EOF
        log_ok "vim mouse integration disabled via ${vimrc}."
    fi
}

setup_timezone() {
    local tz="${Timezone:-UTC}"
    log_info "Setting timezone to ${tz}..."

    ln -sf "/usr/share/zoneinfo/${tz}" /etc/localtime
    echo "$tz" > /etc/timezone
    dpkg-reconfigure -f noninteractive tzdata 2>/dev/null

    log_ok "Timezone set to ${tz}."
}

setup_system_limits() {
    log_info "Configuring system limits..."

    cat > /etc/security/limits.d/lnmp.conf <<'EOF'
*  soft  nofile  65535
*  hard  nofile  65535
*  soft  nproc   65535
*  hard  nproc   65535
EOF

    # sysctl tuning
    cat > /etc/sysctl.d/99-lnmp.conf <<'EOF'
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 65535
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_fin_timeout = 10
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 600
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_max_tw_buckets = 6000
net.ipv4.tcp_fastopen = 3
vm.swappiness = 10
fs.file-max = 655350
EOF
    if ! sysctl -p /etc/sysctl.d/99-lnmp.conf 2>/dev/null; then
        if systemd-detect-virt --container >/dev/null 2>&1; then
            log_warn "Some host-level sysctl settings are unavailable inside this container."
        else
            return 1
        fi
    fi

    # Verify BBR
    if sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
        log_ok "TCP BBR enabled."
    else
        log_warn "BBR not available (kernel may not support it)."
    fi

    log_ok "System limits configured."
}

setup_journald() {
    log_info "Configuring journald log limits..."
    mkdir -p /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/size-limit.conf <<'EOF'
[Journal]
SystemMaxUse=100M
SystemMaxFileSize=20M
EOF
    if ! systemctl restart systemd-journald 2>/dev/null; then
        if systemd-detect-virt --container >/dev/null 2>&1; then
            log_warn "Journald restart is unavailable inside this container."
            return 0
        fi
        return 1
    fi
    journalctl --vacuum-size=20M 2>/dev/null || return 1
    log_ok "Journald limited to 100M total, 20M per file."
}

setup_hosts() {
    if ! grep -Eqi '^127.0.0.1[[:space:]]+localhost' /etc/hosts; then
        echo "127.0.0.1 localhost.localdomain localhost" >> /etc/hosts
    fi
}

setup_sudoers() {
    if [[ ! -f /etc/sudoers ]]; then
        log_info "sudo is not installed; skipping sudoers configuration."
        return 0
    fi

    # Allow sudo group to run without password
    if ! grep -q '^%sudo.*NOPASSWD' /etc/sudoers 2>/dev/null; then
        sed -i 's/^%sudo.*ALL=(ALL:ALL) ALL/%sudo   ALL=(ALL:ALL) NOPASSWD: ALL/' /etc/sudoers
        log_ok "sudo NOPASSWD enabled for sudo group."
    fi
}

check_dns() {
    if ! ping -c1 -W5 google.com &>/dev/null; then
        log_warn "DNS resolution failed. Check /etc/resolv.conf"
    fi
}

create_dirs() {
    install -d -m 0755 /home/wwwroot /home/wwwroot/default /home/wwwlogs
    _ensure_download_cache_directory "$LNMP_SOURCE_CACHE_ROOT"
}

install_docker() {
    [[ "${Enable_Docker:-n}" = 'y' ]] || return 0

    if command -v docker &>/dev/null; then
        log_info "Docker already installed, skipping."
        return 0
    fi

    log_info "Installing Docker with pinned installer ${DOCKER_INSTALL_COMMIT}..."
    download_src "Docker installer" "$DOCKER_INSTALL_URL" "$DOCKER_INSTALL_SHA256"
    sh "${LNMP_SOURCE_CACHE_ROOT}/$(basename "$DOCKER_INSTALL_URL")" 2>&1 | tee -a "$LOG_FILE"
    [[ ${PIPESTATUS[0]} -eq 0 ]] || die "Docker installer failed"
    systemctl enable docker
    systemctl start docker

    if ! docker compose version &>/dev/null; then
        apt-get -y install docker-compose-plugin 2>&1 | tee -a "$LOG_FILE"
    fi

    record_installed_version DOCKER_INSTALLER "$DOCKER_INSTALL_COMMIT"
    log_ok "Docker $(docker --version | awk '{print $3}' | tr -d ',') installed."
}

install_wp_cli() {
    local force="${1:-n}"
    [[ "${Enable_WP_CLI:-n}" = 'y' || "$force" = 'y' ]] || return 0

    if [[ "$force" != 'y' && -x /usr/local/bin/wp ]]; then
        local current
        current=$(timeout 15 /usr/local/php/bin/php /usr/local/bin/wp cli version --allow-root 2>/dev/null | awk '{print $2}')
        if [[ "$current" = "$WP_CLI_VER" ]]; then
            log_info "WP-CLI ${WP_CLI_VER} already installed, skipping."
            return 0
        fi
    fi

    log_info "Installing WP-CLI ${WP_CLI_VER}..."
    download_src "WP-CLI" "$WP_CLI_URL" "$WP_CLI_SHA256"
    install -m 0755 "${LNMP_SOURCE_CACHE_ROOT}/$(basename "$WP_CLI_URL")" /usr/local/bin/wp

    local installed
    installed=$(timeout 15 /usr/local/php/bin/php /usr/local/bin/wp cli version --allow-root 2>/dev/null | awk '{print $2}')
    if [[ "$installed" = "$WP_CLI_VER" ]]; then
        record_installed_version WP_CLI "$WP_CLI_VER"
        log_ok "WP-CLI ${WP_CLI_VER} installed."
    else
        rm -f /usr/local/bin/wp
        die "WP-CLI verification failed: expected ${WP_CLI_VER}, got ${installed:-unknown}"
    fi
}

# Main entry
prepare_system() {
    setup_hosts
    setup_sudoers
    check_dns
    create_dirs
    install_deps
    setup_vim
    setup_timezone
    setup_system_limits
    setup_journald
    setup_swap
    install_docker
}
