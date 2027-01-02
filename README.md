# LNMP Stack

Automated LNMP (Linux + Nginx + MySQL/MariaDB + PHP) environment builder for Ubuntu servers.

All software compiled from source or installed via official binaries — no third-party mirrors, no vendor lock-in.

## Features

- **Ubuntu-only** — Supports Ubuntu 26.04 LTS (recommended), 24.04 LTS, and 22.04 LTS
- **Reproducible source builds** — Nginx and PHP compile from HTTPS sources pinned by version and SHA-256; Nginx embeds the repository-pinned OpenSSL security baseline
- **Auto-tuning** — Nginx workers, file cache, MySQL InnoDB buffer pool, PHP-FPM children automatically calculated based on host CPU/RAM
- **System hardening** — TCP BBR, sysctl tuning, journald log limits, swap auto-creation
- **Modern MIME types** — Installation-managed Nginx `mime.types` includes `.mjs`, `.webmanifest`, `.wasm`, source maps, JSON-LD, modern images, fonts, audio, and video
- **Timezone unified** — Single `Timezone` setting applied across system, PHP, and MySQL
- **Unknown-host rejection** — HTTP requests return 444 and TLS handshakes are rejected unless the Host matches a managed virtual host
- **PHP extension framework** — Registry-based PECL extension compilation
- **Batch extension install** — Pre-configure extensions in config, built automatically during installation
- **Tools included** — Composer and WP-CLI are installed by default; Docker can be enabled in config
- **SSL management** — Let's Encrypt via acme.sh, self-signed certs, expiry monitoring
- **Security hardening** — SSH hardening, optional fail2ban/firewall, per-vhost open_basedir
- **systemd native** — All services managed via systemd with auto-restart on failure
- **Verified official sources** — Every fetched source/tool uses an immutable version or commit plus a required SHA-256 digest
- **Upgrade planning** — Inventory old installations, select outdated components, compile/deploy, validate services, and retain rollback copies
- **Non-interactive mode** — `install.sh --auto`, `lnmp --yes`, and env flags for fully automated deployment (cloud-init / Terraform ready)

## Supported OS

| OS | Version | Status |
|----|---------|--------|
| Ubuntu | 26.04 LTS (Resolute) | ✅ Recommended |
| Ubuntu | 24.04 LTS (Noble) | ✅ Supported |
| Ubuntu | 22.04 LTS (Jammy) | ✅ Supported |

The recommended path is validated on Ubuntu 26.04.1 amd64 with the default
MariaDB engine, Nginx/OpenSSL and PHP source builds, the default PECL
extensions, Composer/WP-CLI, service runtime checks, and `lnmp upgrade plan`.
Oracle MySQL remains intentionally blocked on 26.04 as documented below.

Full `lnmp` and `db` installs currently require `x86_64` / amd64 because the
database engines are installed from official x86_64 binary tarballs. The
`nginx` target can run on `aarch64`, but database installation will stop with a
clear error instead of installing an incompatible binary.

## Software Stack

| Software | Version | Install Method |
|----------|---------|----------------|
| Nginx | 1.30.9 | Compile |
| LuaJIT / lua-nginx-module | 2.1-20261117 / 0.10.29 | Latest mutually compatible stable Lua pair for Nginx (optional) |
| lua-resty-core / lrucache | 0.1.32 / 0.15 | Stable Lua runtime libraries (optional) |
| OpenSSL | 3.5.10 | Embedded in Nginx |
| MariaDB | 11.4.14 LTS | Official binary (default) |
| MySQL | 8.4.13.1 LTS | Official binary (not supported on Ubuntu 26.04) |
| PHP | 8.4.29 (fresh install) | Compile |
| Redis | 8.12.2 | Compile (optional; pinned security release) |
| Memcached | 1.6.47 | Compile (optional) |
| Composer | 2.11.4 | Verified PHAR |
| WP-CLI | 2.12.0 | Verified stable PHAR |
| acme.sh | 3.1.8 | Verified official tarball |
| CrowdSec | 1.8.3 | Verified official x86_64 release (optional) |
| CrowdSec Nginx bouncer | 1.2.6 | Verified Lua remediation component (optional) |

The direct-artifact security baseline was reviewed on **2026-12-18**. It pins
Nginx 1.30.9, OpenSSL 3.5.10, PHP 8.2.37 / 8.3.38 / 8.4.29 / 8.5.14,
MariaDB 11.4.14, MySQL 8.4.13.1, Redis 8.12.2, Memcached 1.6.47,
Composer 2.11.4, WP-CLI 2.12.0, acme.sh 3.1.8, CrowdSec 1.8.3, and the
CrowdSec Nginx bouncer 1.2.6. `versions.conf` remains the complete source of
truth for direct artifacts and extension pins. `SBOM.cdx.json` is generated
from those pins, validates artifact URLs and SHA-256 values, and records
reviewed direct-component advisory findings.

Release pins must use a formal stable upstream tag or release. The release gate
rejects prerelease version markers and moving branch, latest, or nightly URLs;
an immutable upstream commit is accepted only when the upstream artifact has no
versioned release channel.

acme.sh 3.1.8 is the latest immutable upstream tag in this baseline. A client
reporting 3.1.9 may be running an untagged upstream `master` snapshot; it is
classified as `AHEAD` and is not downgraded automatically. LNMP disables
acme.sh's own auto-upgrade switch and retains the repository-pinned renewal
path, preventing formal release pins from drifting to moving upstream code.

WP-CLI 2.12.0 is the pinned stable compatible release. WP-CLI 3.0.1 is not an
installation or upgrade target while
[wp-cli/wp-cli#6520](https://github.com/wp-cli/wp-cli/issues/6520) remains
unresolved: its site-autoloader regression is reproducible against managed
workloads. A future stable target requires upstream resolution plus
candidate-command proof against every managed WordPress workload.

Redis' official version matrix identifies OSS/CE 8.6.3 and the corresponding
maintained release lines as fixes for CVE-2026-25243, CVE-2026-23631, and
CVE-2026-23479. The pinned Redis 8.12.2 security release is therefore recorded
as `not_affected` with that upstream evidence; this is version-scoped and is
not an unqualified CVE-free claim. Formal tags and GitHub releases are created
only by `.github/workflows/release.yml`, which regenerates a tag- and
commit-identified SBOM, fails on every unresolved or unsupported finding, then
requires static, behavior, fresh-install, released-version upgrade, rollback,
and systemd restart gates.

The supported PHP patch targets contain the complete 17 December security
fixes. LNMP continues to deploy `session.upload_progress.enabled=0` as defense
in depth. Fresh installs do not publish a `phpinfo.php`, and PHP upgrades
remove the exact file generated by older LNMP releases.
phpMyAdmin is not installed: the current 5.2.3 release has publicly disclosed
vulnerabilities without a fixed upstream release.

## Quick Start

```bash
git clone https://github.com/nczz/lnmp-stack.git
cd lnmp-stack

# Create your local config (overrides lnmp.conf defaults)
cat > lnmp.conf.local << 'EOF'
Timezone='Asia/Taipei'
MySQL_Root_Password='your_secure_password'
PHP_Extensions_Install='redis imagick apcu'
EOF

# Install full stack
sudo ./install.sh lnmp

# Or non-interactive (cloud-init / Terraform ready)
sudo ./install.sh --auto lnmp
```

> **Note:** Do not edit `lnmp.conf` directly — it will be overwritten by `git pull`.
> Always use `lnmp.conf.local` for your customizations. It is gitignored and persists across updates.

## Configuration

All settings are documented with comments in `lnmp.conf`. Create `lnmp.conf.local` to override any value.

Load order: `versions.conf` → `lnmp.conf` (defaults) → `lnmp.conf.local` (your overrides)

### Database

| Parameter | Default | Description |
|-----------|---------|-------------|
| `DB_Type` | `mariadb` | Database engine: `mariadb` or `mysql` |
| `MySQL_Data_Dir` | `/usr/local/mysql/var` | MySQL data directory |
| `MariaDB_Data_Dir` | `/usr/local/mariadb/var` | MariaDB data directory |
| `MySQL_Root_Password` | (auto-generated) | Root password. If not set, a random one is generated and saved to `.local` |

On Ubuntu 26.04, `DB_Type='mysql'` is blocked by default because Oracle's
official MySQL 8.4 binary client tools still require `libncurses.so.5` and
`libtinfo.so.5`, which are not available from Ubuntu 26.04 repositories. Use
the default `DB_Type='mariadb'` for Ubuntu 26.04. MySQL remains available for
older supported Ubuntu releases where its binary dependencies can be satisfied.

Fresh database installations bind the classic MySQL/MariaDB listener to
`127.0.0.1`. Oracle MySQL's separate X Protocol listener is also bound to
loopback. This is a fresh-install default only: upgrades preserve an existing
operator-owned `/etc/my.cnf`, and remote database access remains an explicit
operator configuration.

### Nginx

| Parameter | Default | Description |
|-----------|---------|-------------|
| `Nginx_Modules_Options` | (empty) | Extra compile options, e.g. `--add-module=/path` |
| `Enable_Nginx_Openssl` | `y` | Compile with latest OpenSSL (HTTP/2, HTTP/3, TLS 1.3) |
| `Enable_Nginx_Lua` | `n` | Compile with Lua module (for WAF, custom logic) |
| `Memory_Allocator` | `jemalloc` | Memory allocator: `jemalloc` or `none` |
| `Vhost_Default_Security_Mode` | `managed` | Policy assigned to new vhosts: `managed`, `api`, `webhook`, `observe`, or `unmanaged` |

Generated HTTP and HTTPS virtual hosts share one FastCGI policy. Nginx verifies
that a canonical lowercase `.php` script exists before forwarding it to
PHP-FPM. Case variants such as `.PHP` and `.pHp`, plus unsupported PHP
path-info on generated vhosts, return 404 before static serving or application
routing. This prevents source disclosure and avoids unnecessary PHP or
WordPress work. The default HTTP server returns status 444 for unknown Host
values, while managed domain vhosts and their explicit ACME HTTP-01 locations
remain reachable.

Existing installations can reconcile the same policy without replacing
operator-owned vhosts:

```bash
lnmp --yes security php-script-guard
```

The repair adds a missing script-existence check to unguarded FastCGI
locations. For recognized generic PHP handlers, it also makes case variants
enter a rejecting location and permits execution only for canonical lowercase
`.php`. Custom exact and application-specific regex locations retain their
matching policy. The transaction backs up each changed file, validates the
complete Nginx configuration, reloads only on success, and restores the
originals on failure.

WordPress vhosts created with `--rewrite wordpress` return 404 for the standard
`/wp-content/plugins` directory entry points and case-insensitive plugin-root
`readme.txt` requests. They also return 404 for any PHP-family file under
`/wp-content/uploads/` (`.php`, `.php5`, `.php7`, `.phtml`, `.phar`, `.pht`,
`.phps`, case-insensitive, with or without trailing PATH_INFO), so a script
dropped into uploads is never handed to PHP-FPM. Public plugin assets and
ordinary uploads remain available; blocking the entire plugin subtree would
break normal CSS, JavaScript, images, fonts, and application endpoints. Existing
installations can add the same baseline, or upgrade an earlier managed block,
without replacing their remaining WordPress rewrite:

```bash
lnmp --yes security wordpress-hardening
```

The repair is idempotent, backs up `rewrite/wordpress.conf`, validates the
complete Nginx configuration, waits for a stable replacement worker, and
restores the original file after validation, reload, or interruption failure.

Existing installations can also replace only their default HTTP/TLS servers
with rejecting catch-alls:

```bash
lnmp --yes security unknown-host
```

This leaves every named vhost unchanged, creates a local default TLS
certificate only when no pair exists, and uses the same backup, validation,
reload, and rollback transaction.
When a legacy `nginx.conf` embeds the port-80 default server, the repair removes
only its `default_server` designation and preserves its remaining listener
options before activating the dedicated rejecting server.
It also inserts the dedicated TLS catch-all include before legacy
`vhost/*.conf` loading when that include is absent.

Existing installations can add the shared per-vhost policy selector without
rewriting any vhost:

```bash
lnmp --yes security vhost-modes
```

The repair inserts one HTTP-level include, creates the project-managed policy
map, validates the complete configuration, and reloads only on success. It is
idempotent and restores both files on failure. Existing vhosts inherit
`managed`; explicit per-vhost mode files are created only when a site is added
or its mode is changed.

Existing installations can migrate active service logs without replacing
unrelated operator policies:

```bash
lnmp --yes security service-logs
```

The repair preserves log contents, restricts `/home/wwwlogs` and its active
`.log` files, pre-creates the managed PHP/Nginx targets, and installs the
365-day policy after a full logrotate parse. A single-purpose older policy for
the same log glob is backed up and retired; any policy that also rotates other
assets stops the migration before files change.

### PHP

| Parameter | Default | Description |
|-----------|---------|-------------|
| `PHP_Modules_Options` | (empty) | Extra compile options, e.g. `--with-pgsql` |
| `Enable_PHP_Exif` | `y` | Image EXIF metadata reading |
| `Enable_PHP_Fileinfo` | `y` | File MIME type detection |
| `Enable_PHP_Ldap` | `y` | LDAP directory access |
| `Enable_PHP_Bz2` | `y` | Bzip2 compression |
| `Enable_PHP_Sodium` | `y` | Modern cryptography (libsodium) |
| `Enable_PHP_Imap` | `n` | Legacy alias that queues the PECL `imap` extension |
| `PHP_Extensions_Install` | `redis imagick apcu` | PECL extensions to compile after install |
| `PHP_FPM_DISABLE_FUNCTIONS` | `exec,passthru,shell_exec,system,popen,proc_open,pcntl_exec,pcntl_fork` | PHP-FPM-only process controls; CLI remains unrestricted for WP-CLI and Composer |

PHP 8.4 moved IMAP out of PHP core and into PECL. Prefer
`PHP_Extensions_Install='redis imagick apcu imap'`; existing
`Enable_PHP_Imap='y'` overrides are treated as a compatibility alias and queue
the same PECL extension during full installs. Fresh installs and PHP upgrades
enforce `session.upload_progress.enabled=0` and
`zend.exception_ignore_args=On` in the effective PHP scan directory's
`99-lnmp-security.ini`, preventing function arguments such as credentials and
tokens from entering production exception traces.

Existing installations can reconcile both settings without replacing
`php.ini` or compatibility overlays:

```bash
lnmp --yes security php-baseline
```

The repair updates only the project-managed security overlay, validates both
CLI and PHP-FPM effective settings, reloads PHP-FPM only after a successful
native configuration test, and restores the prior overlay on failure.
`php-exception-privacy` remains an equivalent command name.

Fresh installs size the shared OPcache from physical RAM. Existing installations
can apply the same profile without replacing `php.ini` or the FPM pool:

```bash
lnmp --yes security php-opcache
```

| Host RAM | OPcache memory | Interned strings | Cached files |
|----------|----------------|------------------|--------------|
| ≤ 1 GiB | 128 MiB | 16 MiB | 10,000 |
| ≤ 2 GiB | 192 MiB | 32 MiB | 40,000 |
| ≤ 4 GiB | 256 MiB | 32 MiB | 40,000 |
| > 4 GiB | 512 MiB | 64 MiB | 100,000 |

The repair explicitly disables JIT and its reserved buffer for web workloads,
refuses competing OPcache directives in other scan-directory files, validates
the effective CLI and PHP-FPM values, and gracefully reloads PHP-FPM. Every
change has a root-only rollback copy under `/var/backups/lnmp/`.

Fresh installs keep CLI `disable_functions` empty, set `enable_dl=Off`, and
apply `PHP_FPM_DISABLE_FUNCTIONS` only to the `[www]` pool through
`php_admin_value`. The default blocks external process creation without
disabling filesystem, logging, socket, or IMAP functions commonly needed by
managed WordPress plugins. Values must be unique comma-separated PHP function
names without spaces. Existing installations remain operator-owned and are not
silently rewritten during an upgrade; change their active `php-fpm.conf`
deliberately, run `php-fpm -t`, then reload PHP-FPM after application smoke.

### Service Logs

Fresh installations provision `/home/wwwlogs` as `root:www` mode `0750` and
pre-create Nginx, PHP-FPM, PHP error, and PHP mail logs as `www:www` mode
`0640`. The installed logrotate policy rotates daily, compresses old logs, and
retains at most 365 rotations for no more than 365 days. Rotation signals
Nginx and PHP-FPM to reopen their files. Existing installations and
operator-managed log policies are not rewritten by component upgrades.

### Tools

| Parameter | Default | Description |
|-----------|---------|-------------|
| `Enable_Composer` | `y` | PHP dependency manager |
| `Enable_Docker` | `n` | Docker + Docker Compose |
| `Enable_WP_CLI` | `y` | WordPress command-line tool |

### System

| Parameter | Default | Description |
|-----------|---------|-------------|
| `Timezone` | `Asia/Taipei` | Applied to system, PHP, and MySQL |
| `Default_Website_Dir` | `/home/wwwroot/default` | Default website root |
| `Enable_Swap` | `y` | Auto-create swap when RAM < 2GB |
| `Auto_Install` | `n` | Skip prompts (set automatically by `--auto` flag) |

### Security

| Parameter | Default | Description |
|-----------|---------|-------------|
| `Enable_Fail2ban` | `n` | Install and reconcile managed SSH + Nginx jails. Existing hosts apply changes with `lnmp --yes security fail2ban`. |
| `Fail2ban_MDT_Log` | (empty) | Optional absolute `MDT_SECURITY_FAIL2BAN_LOG_PATH`; enables the managed direct-origin `MXP_F2B_V1` jail. |
| `Firewall` | `iptables` | `ufw`, `iptables`, or `n` (disabled). Firewall modes open IPv4/IPv6 SSH, HTTP, and HTTPS. |
| `Acme_Email` | (empty) | Email for Let's Encrypt/acme.sh registration. Optional (used only for expiry notices). Enables unattended SSL issuance. Can also be set via `ACME_EMAIL` env. |

For durable reconciliation on an existing host, set `Fail2ban_MDT_Log` in
`lnmp.conf.local`. `lnmp --yes security fail2ban --mdt-log <path>` is a
one-invocation override; it does not rewrite operator configuration. A later
reconciliation with an empty desired path removes only the managed MDT jail and
filter while preserving operator-owned Fail2ban files.

## Auto-Tuning

Configs are automatically optimized based on server specs:

| Parameter | Formula |
|-----------|---------|
| Nginx `worker_processes` | = CPU cores |
| Nginx `worker_connections` | = CPU cores × 1024 (max 65535) |
| Nginx `open_file_cache max` | 50K ~ 900K based on RAM |
| Nginx `mime.types` | Project-managed modern MIME map deployed at install time |
| MySQL `innodb_buffer_pool_size` | = 50% of RAM (min 128M) |
| MySQL `max_connections` | 64 ~ 512 based on RAM |
| PHP-FPM `pm.max_children` | = 30% of RAM ÷ 40MB per child |
| PHP `memory_limit` | 64M ~ 512M based on RAM |
| PHP OPcache | RAM-tiered 128M/16M/10K through 512M/64M/100K; JIT disabled |

## System Initialization

The installer automatically configures the host environment:

- **TCP BBR** — Enables BBR congestion control
- **sysctl tuning** — TCP fastopen, keepalive, port range, file limits, swappiness
- **journald limits** — 100M total, 20M per file to prevent log bloat
- **ulimit** — nofile/nproc set to 65535
- **Swap** — Auto-created when RAM < 2GB
- **sudo NOPASSWD** — Enabled for sudo group
- **Timezone** — System, PHP, and MySQL all set from single config value

## Install Modes

```bash
sudo ./install.sh lnmp          # Full stack: Nginx + MySQL + PHP
sudo ./install.sh nginx         # Nginx only
sudo ./install.sh db            # Database only
sudo ./install.sh --auto lnmp   # Non-interactive
```

## Service Management

Bash completion is installed automatically — press `Tab` to autocomplete commands and options.

```bash
lnmp start                # Start all services
lnmp stop                 # Stop all services
lnmp restart              # Restart all services
lnmp reload               # Reload Nginx + PHP-FPM configs
lnmp status               # Show service status with versions
lnmp kill                 # Force kill all LNMP processes
```

## Version Inventory and Upgrades

```bash
# Read-only; root is not required.
lnmp upgrade inspect
lnmp upgrade plan

# Adopt an older lnmp-stack runtime after inspect passes. This records actual
# runtime state and a protected configuration/build manifest; it does not
# replace binaries or active configuration.
sudo lnmp --yes upgrade adopt

# Compile/deploy selected installed components.
sudo lnmp --yes upgrade apply nginx php

# Apply installed patch-level updates marked OUTDATED. Missing optional
# components and release-series transitions remain unchanged.
sudo lnmp --yes upgrade apply outdated

# Preview or perform safe cleanup. Transient source/build cache is removable;
# pending, rolled-back, failed, and unclassified backups are never pruned.
sudo lnmp --yes upgrade cleanup --dry-run
sudo lnmp --yes upgrade cleanup

# REVIEW means a release-series transition. Inspect application compatibility,
# then approve that component explicitly.
sudo lnmp --yes upgrade apply php
```

Selectable components:

```text
nginx php db redis memcached composer wp-cli acme
ext:redis ext:imagick ext:apcu ext:swoole ext:memcached ext:imap
phpmyadmin (legacy vulnerable deployment removal only)
```

`inspect` checks OS and architecture, systemd ownership and the exact managed
daemon (including a single verified daemon inside a legacy forking service
cgroup), native Nginx/PHP-FPM configuration tests, effective PHP configuration
and scan directories, dynamic extensions, free space, and the normal version
plan.
`adopt` requires that preflight to pass, then records detected runtime versions
and a root-only manifest with build arguments and configuration hashes. It does
not rewrite active service or application files.

`plan` compares runtime versions with `versions.conf`, checks the recorded
OpenSSL patch-set marker for Nginx, and verifies the PHP upload-progress and
public-`phpinfo.php` mitigations. Nginx, PHP, and database release-series
changes, Redis major-version changes, and WP-CLI major-version changes are
marked `REVIEW`; `outdated` never implicitly applies them. Explicitly
selecting that component records the operator's approval and proceeds. The
plan prints the actual PHP configuration and scan directories, active dynamic
extension directives, and any unmanaged extension that would block a PHP
replacement.

Before downloading or compiling, `apply` rejects a service whose systemd
`MainPID` does not execute the expected managed binary, invalid live
configuration, a PHP configuration-root or scan-directory layout that needs an
explicit migration, and less than 5 GiB free on any filesystem holding the
repository build cache, `/usr/local` staging area, or protected backup
directory. These checks run before runtime files are changed.

`apply` recompiles source components, validates the changed service, and
restores the previous binary/prefix when validation fails. PHP patch upgrades
retain same-ABI extension binaries, including custom loaders, and require the
exact pre-upgrade module inventory afterward. A reviewed PHP release-series
transition rebuilds project-supported extensions and rejects unmanaged ones
before mutation. Before compiling PHP, hosts with less than 4 GiB of currently
available RAM plus free swap receive a root-only temporary swap file sized to
meet that build-memory floor. This preserves headroom for live services instead
of treating memory they already consume as build capacity. The swap file is not
added to `fstab`; successful, failed, and explicit cleanup paths deactivate and
remove it. PHP is installed into a same-filesystem
candidate prefix seeded from the active configuration, checked for the exact
target version, and swapped into place only after the core build succeeds;
PHP-FPM is not stopped during core PHP compilation. Each run writes
a root-only log under `/var/log/lnmp/`. Core rollback copies are stored under
`/var/backups/lnmp/`, carry an explicit completion or rollback status, and
rollback service health is checked and reported. A process lock serializes
adoption, deployment, and cleanup mutations. Interrupted source downloads
resume within bounded retries in the dedicated root-owned
`/var/cache/lnmp/src` tree and are accepted only after the pinned SHA-256
matches. A completed response with a bad digest is discarded before retry.
Verified downloads and extracted build trees in that cache are
transient and removed after every apply, including failed runs. Legacy
phpMyAdmin directories are marked `OUTDATED`; applying that item creates a
protected backup and removes the web-served copy because no fixed upstream
release is available.

`cleanup` always removes the transient source/build cache unless a configured
Nginx custom-module path still references it. Completed rollback directories
expire after 30 days while at least the newest three are retained. Pending,
rolled-back, rollback-failed, symlinked, and legacy unclassified directories
are never removed automatically. Use `--dry-run` before changing retention
state; rollback copies needed for an observation window remain intentional,
root-only data rather than temporary residue.

An upgrade preserves operator-owned active configuration instead of
regenerating it from fresh-install templates. Nginx/Redis configuration,
database defaults, applicable systemd units, PHP `php.ini`, `php-fpm.conf`,
pool files, and extension INI tuning are copied into the protected rollback
area and compared before the upgraded service is accepted. PHP additionally
records before/after module inventories and a root-only `php-config.diff`.
Every previously loaded module must remain available. A reviewed PHP
release-series transition may update the project-managed
`php.d/99-lnmp-security.ini` overlay and migrate an `extension_dir` value that
exactly matches the previous effective extension directory to the new compiled
ABI directory. Same-series patch upgrades preserve the active configuration
byte-for-byte. Both paths cover legacy installations whose original compile,
configuration, or scan prefix differs from `/usr/local/php`.

Before a PHP build, dynamic extension directives and loaded modules are
inventoried. Same-series patch upgrades preserve the compatible ABI directory
and verify the exact module inventory, including unmanaged custom extensions.
For a release-series transition, extensions registered in `lib/extensions.sh`
are rebuilt against the new PHP API without overwriting existing INI tuning;
an unmanaged extension such as a custom loader or debugger blocks the upgrade
before binaries change. Add pinned source/build metadata and tests rather than
silently dropping the capability.

Existing virtual hosts, certificates, webroots, and database data directories
remain in place. Before an Nginx build, the upgrader inspects the current
`nginx -V` module arguments and refuses to remove an untracked custom module;
add that exact option to `Nginx_Modules_Options` in `lnmp.conf.local` first.
Redis readiness checks honor the configured TCP port or Unix socket and treat
an authentication challenge as proof that the server finished loading without
exposing credentials.

Service interruption contracts are component-specific:

- Nginx uses a socket-preserving binary hot upgrade. New socket-bearing workers
  must remain stable before old workers are retired. Existing connections may
  drain for up to 120 seconds; overlong old-generation connections can be
  terminated after that bound. A late rollback may require a brief restart.
- PHP-FPM, Redis, Memcached, and database activation includes a bounded service
  stop/restart even though compilation and staging happen before the stop.
  A previously active Nginx service is restored immediately after PHP-FPM when
  an operator-owned systemd dependency propagates that stop.
- Explicit `lnmp restart`, host restart, and reboot interrupt active
  connections. CrowdSec or Hub failure remains fail-open at local Nginx.

The privileged upgrade harness starts from the exact published v1.7.46 commit,
keeps short requests and throttled transfers active across Nginx activation,
compares operator configuration, vhosts, certificates, webroots, symlinks,
modes, ownership, service overrides, and version state, injects a
crash-looping-worker rollback fault on Ubuntu 24.04, and verifies a clean
systemd shutdown/start. CI runs successful upgrades on Ubuntu 22.04, 24.04,
and 26.04:

```bash
LNMP_UPGRADE_UBUNTU=24.04 tests/integration/upgrade/run.sh
```
On an ARM64 Docker host, set `LNMP_UPGRADE_PLATFORM=linux/arm64` to exercise
the native platform without QEMU filesystem-emulation failures. CI retains the
default `linux/amd64` path.

Database upgrades require `/root/.my.cnf`. Before changing binaries, the
command writes a compressed `--all-databases` logical dump under
`/var/backups/lnmp/`. The dump itself is mode `0600` inside a mode `0700`
rollback directory. The previous database binary prefix is retained beside
the live prefix. Previously active Nginx and PHP-FPM services are restored if
systemd stops them with the database through dependency relationships. A
failed deployment attempts binary rollback, but database metadata changes can
be one-way; retain the logical dump until application checks pass. Custom data
directories remain in place.

## Virtual Host Management

```bash
# HTTP-01 remains the default.
lnmp vhost add example.com --rewrite wordpress --ssl --redirect

# DNS-01 is explicit and supports wildcard aliases.
lnmp vhost add example.com --domains "*.example.com" --ssl \
  --challenge dns --dns-provider dns_cf \
  --dns-credentials /etc/lnmp/cloudflare-dns.env --redirect


# Canonicalize every declared alias in one hop while preserving path/query.
lnmp vhost add example.com --domains "www.example.com" --ssl --redirect \
  --canonical-domain example.com

# Change or disable the policy on an existing vhost.
lnmp vhost canonical example.com --to www.example.com
lnmp vhost canonical example.com --off

# API and webhook modes never require browser CAPTCHA.
lnmp vhost add api.example.com --security-mode api

# One explicit field changes or opts a site out of dynamic enforcement.
lnmp vhost security example.com --mode unmanaged
lnmp vhost del example.com
lnmp vhost list
```

Options include `--domains`, `--webroot`, `--rewrite`, `--security-mode`,
`--ssl`, `--challenge`, `--dns-provider`, `--dns-credentials`, `--dns-sleep`,
`--redirect`, and `--canonical-domain`.

| Mode | Contract |
|------|----------|
| `managed` | Shared browser-oriented detection and enforcement |
| `api` | API-safe enforcement; no browser CAPTCHA |
| `webhook` | Webhook-safe enforcement; no browser CAPTCHA |
| `observe` | Detection and decision visibility without request blocking |
| `unmanaged` | Skip optional dynamic enforcement; core LNMP hardening remains |

The selector is independent of any upstream proxy. Local enforcement can use
it with direct-origin traffic; an optional edge proxy can consume the same
policy later. Sites on one host share high-confidence decisions by default,
while this single mode field preserves application-specific handling.

`--redirect` remains the independent HTTP-to-HTTPS switch.
`--canonical-domain` selects one exact name already declared by the primary
domain or `--domains`; it never invents a DNS name or certificate SAN. Every
other declared name redirects with HTTP 301 to that target, preserving
`$request_uri` and bypassing `/.well-known/acme-challenge/`. Without
`--redirect`, an HTTP alias remains HTTP and an HTTPS alias remains HTTPS.
Combining both options sends HTTP and HTTPS aliases directly to the canonical
HTTPS URL in one hop. Wildcard server names are intentionally rejected for a
canonical policy because their broad redirect ownership is ambiguous.

Existing vhosts can change the target transactionally with
`lnmp --yes vhost canonical <domain> --to <declared-domain>` or remove only the
managed policy with `--off`. The command backs up the vhost, validates the full
Nginx configuration, reloads only a healthy service, and restores the original
file on validation or reload failure.

Generated PHP locations include the shared `php_fastcgi.conf` existence policy
and reject noncanonical PHP case variants before static serving, application
routing, or PHP-FPM. For existing vhosts,
`lnmp --yes security php-script-guard` applies the same guards transactionally
without replacing unrelated directives.

WordPress plugin directory entry points and plugin-root `readme.txt` files
return 404 when `--rewrite wordpress` is selected. GET, HEAD, and POST receive
the same response; plugin-root `readme.txt` matching is case-insensitive and
ignores query strings. Normal plugin assets remain reachable. PHP-family files
under `wp-content/uploads` receive the same 404 before static serving or
PHP-FPM, independent of whether the file exists. This deterministic path policy
complements CrowdSec's behavioral detection and does not require Cloudflare.
The server rewrite phase applies this baseline before custom exact, regex, or
`^~` plugin locations can select a handler. A plugin that intentionally keeps
executable PHP under uploads must move it elsewhere; the policy has no
per-plugin exception.

## Shared CrowdSec Protection (Optional)

CrowdSec is opt-in and does not require Cloudflare or another upstream proxy.
The local Nginx bouncer enforces shared high-confidence decisions for
`managed`, `api`, and `webhook` vhosts. `observe` records Nginx activity
without request enforcement; `unmanaged` skips optional dynamic enforcement.
ACME HTTP-01 paths always bypass remediation.

On an existing installation, add the selector explicitly before installing
CrowdSec; a failed CrowdSec install never migrates an untouched Nginx layout:

```bash
lnmp --yes security vhost-modes
```

The pinned bouncer requires Nginx to have been built with Lua. Existing hosts
are never recompiled automatically:

```bash
# Set before a fresh Nginx install, or review then explicitly upgrade Nginx.
Enable_Nginx_Lua='y'


# Hosts from an earlier CrowdSec release: this reports Nginx OUTDATED when
# either pinned Resty runtime is missing, even if the Nginx version is current.
lnmp upgrade plan
lnmp --yes upgrade apply nginx

# One host: log processor + LAPI + AppSec + Nginx bouncer.

lnmp --yes crowdsec install --role standalone

# Shared controller. An active default-deny UFW policy is required. Each
# repeatable source CIDR becomes the only managed path to the private LAPI.
lnmp --yes crowdsec install --role controller --listen 10.0.0.5:8080 \
  --controller-node 10.0.0.8/32 \
  --controller-node 10.0.0.9/32
```
The Nginx upgrade snapshots the complete Lua 5.1 runtime tree, reconciles only
the project-managed CrowdSec include with the packaged Lua cjson path, and
requires a stable replacement worker before retiring the old generation. A
failure restores the prior binary, Nginx configuration, Lua libraries, and
version state.

For each node, generate one machine credential file and a bouncer key on the
controller, transfer them over a secure channel, and keep each file mode 600:

```bash
cscli machines add web-02 -f /root/web-02-machine.yaml
cscli bouncers add web-02-nginx -o raw > /root/web-02-bouncer.key
chmod 600 /root/web-02-machine.yaml /root/web-02-bouncer.key

lnmp --yes crowdsec install --role node \
  --lapi-url http://10.0.0.5:8080 \
  --machine-credentials /root/web-02-machine.yaml \
  --bouncer-key-file /root/web-02-bouncer.key
```

Secrets are accepted only through operator-owned, non-symlink private files;
they are never accepted as command values or printed. Installation requires an
IP-literal LAPI URL, requires the machine credential file to name that same
endpoint, disables curl user configuration and proxies for the secret-safe
authentication probe, and verifies both machine credentials and the bouncer
key before enabling Nginx enforcement. The controller LAPI is plain HTTP
unless the operator supplies a private TLS/VPN transport, so it must not be
exposed directly to the Internet. Controller installation rejects loopback
listeners and public, loopback, link-local, or all-address source CIDRs. It
requires active default-deny UFW and transactionally inserts source-scoped
private/VPN node allows followed by an explicit catch-all deny ahead of every
existing rule, so broad, ranged, or application-profile rules cannot expose
new LAPI connections. Equivalent pre-existing rules are rejected rather than
reordered or adopted; final order is verified and rollback removes only rules
recorded as newly inserted.

Default content installs Nginx detection, generic and WordPress-specific
virtual patching, WordPress brute-force and probe detection, and CrowdSec's
maintained good-actor whitelist (including verified search crawlers).
WordPress support is additive: generic AppSec and Nginx detection remain active
for every managed workload. The default does not install full OWASP CRS or emit
CAPTCHA decisions because broad anomaly rules require workload-specific tuning;
this keeps API, webhook, checkout, upload, and administration traffic
non-interactive and avoids making an unreviewed false positive a production
outage. Static operator allowlists take effect immediately:

```bash
# Run on a standalone host or the controller; nodes consume that shared state.
lnmp --yes crowdsec allow add 192.0.2.0/24
```

Hub content updates, their optional daily schedule, and existing-install repair
are separate operations:

```bash
lnmp crowdsec status
lnmp crowdsec inspect
lnmp --yes crowdsec repair
lnmp --yes crowdsec rules update

# Explicit opt-in. Existing installations remain unchanged until enabled.
lnmp --yes crowdsec rules schedule enable
lnmp crowdsec rules schedule status
lnmp --yes crowdsec rules schedule disable
```

`crowdsec repair` idempotently reconciles the managed systemd sandbox, required
raw-log parser, and project-required Hub collections. Missing Hub content first
uses the same locked, backed-up, health-checked rule-update transaction described
below; service and parser repair then proceeds independently. It stops only a
healthy existing engine, preserves a root-only copy of the service unit plus
complete managed configuration and data trees, and restores each failed
transaction with service-health proof.

Manual and scheduled rule updates share one non-blocking lock. Each run first
downloads only the Hub index while CrowdSec remains active. If the index is
unchanged, required managed content is verified and the engine is not stopped.
When the index changed or newly required managed content is absent, LNMP
restores the prior index when needed, stops CrowdSec, captures a consistent
root-only backup of the complete managed configuration and data trees, applies
the new index, upgrades installed Hub content, installs newly required parsers
and collections, validates the resulting inventory plus the complete engine
configuration, then requires both service and LAPI health. This lets an enabled
schedule adopt new project-required collections on an existing host even when
the upstream index itself is unchanged. Failure or termination restores both
trees and proves LAPI health; the Nginx bouncer remains fail-open while LAPI is
unavailable.

The opt-in systemd timer runs daily with a stable host-specific delay of up to
six hours, catches up after downtime, and records root-only last-attempt,
last-success, result, backup, role, and Hub-index hash state. Standalone,
controller, and node roles use the same content transaction. This does not
interfere with controller/node decision sharing: Hub content remains local to
each processing engine, while decisions continue through LAPI. Staggered node
timers avoid a fleet-wide update window. The timer updates only Hub content;
CrowdSec and bouncer binaries remain immutable pins in `versions.conf`.

A failed repair, rule, or firewall rollback is retained and reported as
`rollback-failed`; a failed schedule-unit rollback exits `75`. Interrupted
fresh installations remove only paths and version state proven absent at
preflight; pre-existing role/version records are rejected. The systemd sandbox
exposes `/home/wwwlogs` read-only so Nginx acquisition remains functional
without exposing hosted application trees.
The official engine release pin is currently x86_64; other architectures stop
with exit 69 rather than installing an unreviewed build.

### CrowdSec Central API and Community Blocklist (Optional, off by default)

Install and repair never contact the CrowdSec Central API (CAPI). A fresh
install writes `sharing: false`, `pull.community: false`, and
`pull.blocklists: false` plus all four console sharing options as `false`, so
neither upstream defaults nor a later manual registration can export data
implicitly. Decisions come only from local detection until you opt in.

```bash
lnmp --yes crowdsec capi enable --direct-origin       # pull Community list, share nothing
lnmp --yes crowdsec capi enable                       # same, on a host with Cloudflare real-IP
lnmp --yes crowdsec capi enable --sharing on          # also contribute signals
lnmp --yes crowdsec capi enable --pull-community off --sharing on
lnmp --yes crowdsec capi enable --pull-blocklists on  # also console-subscribed lists
lnmp --yes crowdsec capi disable
lnmp crowdsec capi status [--remote]
```

Pulled decisions and shared signals are keyed on the client address Nginx
sees. Behind a proxy that does not restore visitor addresses, pulled IPs would
never match real visitors and shared signals would name the proxy. A host
cannot tell whether a proxy fronts it, so `enable` requires you to state which
case applies:

|Host state|`enable` result|
|---|---|
|Cloudflare real-IP configured and healthy|Proceeds|
|Cloudflare real-IP configured but failing inspection or Nginx stopped|Refused, exit `69`|
|No real-IP configuration, no `--direct-origin`|Refused, exit `64`|
|`--direct-origin` while real-IP is configured|Refused, exit `64`|

Refusals happen before the configuration lock, any backup, or any registration,
so nothing changes. Behind Cloudflare, run
`lnmp --yes cloudflare real-ip update` first. `--direct-origin` is your
statement that visitors connect to this host directly; the tool cannot verify
it, and it recognizes only the Cloudflare real-IP file. Behind any other CDN or
proxy, restore client addresses in Nginx yourself before enabling, and do not
treat a passing gate as proof. `disable` needs no declaration.

`capi status` never contacts the Central API; it queries the local CrowdSec API
and files. It reports the edge-identity state, the
number of active decisions grouped by origin and scope (for example
`CAPI Ip`, `CAPI Range`, `crowdsec Ip`), and the contents of the
`lnmp-good-actors` allowlist (first 20 entries). Use it daily during the first
week to compare against your Nginx 403 log before widening the rollout. If the
local API cannot be reached it prints `unavailable` instead of failing.

`enable` registers an anonymous machine with `api.crowdsec.net`. No CrowdSec
account, email, or Console enrollment is involved. It is valid on standalone
and controller hosts; nodes consume the controller's decisions. The three
switches are independent. An omitted switch takes its default (`--sharing off`,
`--pull-community on`, `--pull-blocklists off`); re-running `enable` rewrites
all three, so it is also how you change them.

What each switch means:

|Switch|Effect|
|---|---|
|`--sharing on`|Sends alert metadata: scenario name and hash, timestamp, machine ID, source IP and geolocation. Also reveals the enabled scenario list at login, which identifies hosted software such as WordPress.|
|`--pull-community on`|Pulls the Community Blocklist. Size depends on CrowdSec's tier: about 3,000 IPs (Lite) for engines that do not contribute, 15,000 (Community) for regular contributors, up to 60,000 for paid plans. Without `--sharing on` expect the Lite list.|
|`--pull-blocklists on`|Pulls blocklists subscribed in a CrowdSec Console account. Each list declares its own decision scope.|

The Community Blocklist consists of individual IP addresses. CrowdSec's
documentation describes it as a list of malicious IPs and sizes each tier in
IPs; it does not describe ASN or country entries. The pinned Nginx bouncer
enforces only decisions with scope `ip` or `range` and skips any other scope
with a warning, so an ASN or country decision could not block traffic here
even if one were delivered.

Custom, tainted, manual, and context sharing stay off regardless of the
switches. Pulled IPs are banned with HTTP 403 on `managed`, `api`, and
`webhook` vhosts, with no CAPTCHA fallback; shared NAT or cloud egress
addresses can be caught. Add known callbacks and offices first with
`lnmp --yes crowdsec allow add`. Behind Cloudflare or another proxy, run
`lnmp --yes cloudflare real-ip update` before sharing so signals and bans use
visitor addresses. Roll out to a few hosts and review `cscli decisions list`
and Nginx 403s before widening.

Each change is a transaction: it validates the engine, takes the rule-update
lock, backs up the three affected files root-only under `/var/backups/lnmp/`,
restarts CrowdSec, and requires LAPI and (for `enable`) Central API
authentication. Failure or termination restores the files and proves service
health. The client cannot delete the remote machine record; `disable` removes
the local credentials and the pulled decisions (`CAPI` and `lists` origins),
and the backup keeps the old credentials. `capi status` without `--remote`
reads local files only because `cscli capi status` authenticates against a
rate-limited API and must not be polled. Hosts installed by an earlier release
have no explicit keys, so `status` shows `default(on)` until `enable` or
`disable` writes them. That state is harmless while unregistered.

## Cloudflare Edge Integration (Optional)

Cloudflare is not required. Without it, local CrowdSec, per-vhost modes,
HTTP-01, and direct-origin traffic behave exactly as documented above. Existing
hosts remain unchanged. Before enabling trusted real-IP handling, explicitly
run `lnmp --yes security vhost-modes`; the updater refuses an unmigrated layout
instead of silently changing it. AOP and proxy-only never install the selector.

Trust Cloudflare's current proxy ranges before using `CF-Connecting-IP`:

```bash
lnmp --yes cloudflare real-ip update
lnmp cloudflare real-ip inspect
```

The updater fetches both official HTTPS CIDR lists without an API token,
rejects incomplete, private, duplicate, overlapping, or non-canonical ranges,
then validates and reloads Nginx transactionally. It trusts exactly one
Cloudflare hop; direct clients cannot supply a trusted `CF-Connecting-IP`.
When proxy-only mode is active, the same transaction refreshes both live and
reboot-persistent nftables sets or restores the previous Nginx and firewall
state. Re-run it periodically to follow Cloudflare range changes.
On a host already using proxy-only mode, the same update also replaces an
older persistence unit, activates it, and installs the Nginx requirement
ordering even when the official CIDR content has not changed.


Authenticated Origin Pulls are opt-in per vhost:

```bash
lnmp --yes cloudflare aop enable example.com \
  --ca-file /root/cloudflare-origin-pull-ca.pem
lnmp --yes cloudflare aop disable example.com
```

The named vhost must have exactly one HTTPS server. LNMP validates the CA,
backs up the vhost, and rolls back failed Nginx validation, reload, or
termination signals. Configure the matching certificate at Cloudflare before
enabling AOP; otherwise proxied requests fail closed. Other vhosts, including
direct-only applications, remain unchanged. Proxy-only must be disabled for
the vhost before its required AOP policy can be removed.
Vhost deletion is refused while its managed AOP marker or CA remains, preventing
orphaned firewall trust. Disable proxy-only, then AOP, before deleting the
vhost. If a prior manual change already removed the vhost or managed marker,
use `lnmp --yes cloudflare aop cleanup example.com`; cleanup refuses any active
Nginx CA reference or unresolved proxy-only listener state and retains a
protected rollback copy.

For a dedicated origin IP, proxy-only mode can also reject non-Cloudflare
connections at nftables before Nginx:

```bash
lnmp --yes cloudflare proxy-only enable --listen 192.0.2.10:443
lnmp cloudflare proxy-only inspect
lnmp --yes cloudflare proxy-only disable --listen 192.0.2.10:443
```

This mode inspects the complete active Nginx configuration, refuses
service-bearing wildcard/shared `:443` listeners, and requires every vhost on
the selected exact listener to have a complete managed AOP stanza and installed
CA. The rejecting default TLS catch-all is permitted. Its dedicated persistent
nftables table loads after standard firewall services, coexists with
UFW/iptables rules, and survives reboot. Port 80 is never restricted,
preserving HTTP-01 renewal. Use a separate origin address for mixed Cloudflare
and direct HTTPS workloads.

Cloudflare's supported Workers Routes API cannot set or verify route fail-open
behavior, and the retired legacy CrowdSec Worker bouncer cannot own the
more-specific no-script exclusions required for HTTP-01 and per-vhost bypass
modes. LNMP therefore does not automate CrowdSec Worker route deployment;
doing so could
block a mixed-policy vhost or turn a Worker failure/quota event into an origin
outage. Shared decisions remain enforced by the local Nginx bouncer and
standalone/controller/node LAPI topology. Cloudflare WAF policy remains
independently operator-managed.

Early development revisions could install a CrowdSec Cloudflare Worker bouncer.
Because the supported Routes API cannot prove fail-open behavior, current LNMP
keeps only a retirement path:

```bash
lnmp --yes cloudflare edge-sync cleanup
```

Cleanup stops the legacy unit, invokes its authenticated remote-delete mode
while the private config is still available, and removes local binary, config,
unit, state, and version records only after remote deletion succeeds. A failed
or interrupted remote deletion preserves local recovery files, restores and
verifies the unit's previous enabled/active state, and prints a root-only
backup path. Inspect that backup and rerun cleanup after correcting
Cloudflare/LAPI access; do not manually remove the local files until Worker
routes have been removed.

## Privileged systemd Integration Tests

The behavior tests under `tests/` isolate individual transactions. Two
privileged integration harnesses exercise real services. The fresh-install
harness installs the pinned Lua-enabled Nginx build and CrowdSec engine in an
amd64 Ubuntu 24.04 container with real systemd and network privileges:

```bash
tests/integration/systemd/run.sh
LNMP_UPGRADE_UBUNTU=24.04 tests/integration/upgrade/run.sh
```

The fresh-install harness builds `tests/integration/systemd/Dockerfile`; the
upgrade harness builds `tests/integration/upgrade/Dockerfile`. Each starts PID
1 as systemd with a private cgroup namespace and network privileges. Together
they verify:

- all five vhost security modes, shared CrowdSec decisions, ACME bypass, Hub
  good-actor content, and operator allowlist persistence;
- a real failed `nginx -t` activation and its retained vhost rollback record;
- CrowdSec LAPI, AppSec/Hub collections, transactional rule updates, service
  restart, and local operation without Cloudflare;
- explicit Cloudflare real-IP opt-in, per-vhost AOP client authentication, and
  persistent dedicated-listener nftables proxy-only policy.
- released-version Nginx hot-upgrade traffic continuity, complete operator-state
  preservation, crash-loop rollback, and post-systemd-restart readiness.

Docker must support `--privileged`, private cgroup namespaces, and
`linux/amd64` execution. On ARM workstations Docker uses amd64 emulation
because the repository-pinned CrowdSec engine is x86_64-only. The runs
download and build pinned upstream sources, fetch the exact published upgrade
fixture, and may fetch current CrowdSec Hub and Cloudflare IP content, so they
require outbound HTTPS.

`--privileged` is not a security boundary on native Linux. Run this harness in
a disposable VM or disposable CI runner; Docker Desktop/OrbStack already place
the daemon in a VM. The container uses Docker's private network and cgroup
namespaces, does not publish ports, and does not intentionally modify the host
firewall. Docker itself may create bridge/firewall state. Failed runs print
bounded service diagnostics; set `LNMP_E2E_KEEP_CONTAINER=1` to retain the
container, including its repository snapshot, for inspection.

## SSL Certificate Management

HTTP-01 stays backward-compatible and is the default:

```bash
lnmp ssl install example.com
```

DNS-01 is opt-in. It does not require port 80, an existing vhost, or A/AAAA
records pointing at this host, and it can issue wildcard certificates:

```bash
install -d -m 700 /etc/lnmp
install -m 600 /dev/null /etc/lnmp/cloudflare-dns.env
printf '%s\n' 'CF_Token=REPLACE_WITH_ZONE_SCOPED_TOKEN' \
  > /etc/lnmp/cloudflare-dns.env

lnmp --yes ssl install example.com --domains "*.example.com" \
  --challenge dns --dns-provider dns_cf \
  --dns-credentials /etc/lnmp/cloudflare-dns.env
```

| Provider | Hook | Required credential source |
|----------|------|----------------------------|
| Cloudflare | `dns_cf` | `CF_Token`; optional `CF_Account_ID`, `CF_Zone_ID` |
| AWS Route53 | `dns_aws` | `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY`, or ECS/EC2 IAM role |
| Alibaba Cloud DNS | `dns_ali` | `Ali_Key` + `Ali_Secret` |
| DNSPod.cn | `dns_dp` | `DP_Id` + `DP_Key` |

The credentials file is parsed as literal, unquoted `NAME=value` records; it
must be a non-symlink regular file owned by the operator and inaccessible to
group/others. Provider credentials are never accepted as CLI values or printed
by LNMP. acme.sh persists the credentials needed for unattended renewal under
its root-only home. Manual DNS mode is intentionally unsupported because it
cannot renew automatically.

```bash
lnmp ssl renew                         # Repair managed vhosts, then renew all
lnmp ssl renew example.com             # Repair managed vhosts, then renew one
lnmp ssl revoke example.com            # Revoke and remove certificate
lnmp ssl list                          # List certs with expiry
lnmp ssl self example.com              # Self-signed cert; copies vhost aliases
lnmp ssl self example.com --domains "www.example.com"
lnmp --yes ssl repair                  # Migrate legacy HTTP-01 vhost layouts
```

HTTPS redirects use a server-level request-URI guard that excludes
`/.well-known/acme-challenge/` before returning 301; they do not create a
second `location /` that could conflict with WordPress or other rewrite rules.
The ACME challenge also has an explicit higher-priority location in both HTTP
and HTTPS server blocks. This keeps renewal reachable after cached
authorizations expire. `ssl repair`
migrates existing project-generated vhosts atomically, runs `nginx -t`, reloads
only valid configuration, and restores the originals on failure. It prints the
root-only backup directory under `/var/backups/lnmp/`. `ssl renew` runs the same
idempotent repair before invoking acme.sh.

Self-signed certificates include the primary domain and aliases as SANs. When
`--domains` is omitted, aliases come from the existing vhost's first
`server_name`; an existing HTTPS block is reconciled instead of skipped.

- Uses Let's Encrypt as default CA
- EC-384 key type by default; explicit legacy EC-256 requests use acme.sh's
  required force override
- HTTP-01 remains the default; DNS-01 must be selected explicitly
- ACME account/domain configuration is restricted to mode `600`
- HTTPS catch-all with `ssl_reject_handshake` prevents cert leakage via IP

## Agent / Non-Interactive Usage

All `vhost`, `ssl`, and `db` subcommands are safe to drive from AI agents, CI,
cloud-init, or `ssh host 'cmd'` — they never hang on a prompt. The same
commands still prompt interactively when run from a real terminal, so human and
automated use share one code path.

See command-specific help (`lnmp --help`, `lnmp vhost add --help`,
`lnmp ssl --help`, `lnmp ssl install --help`, `lnmp db --help`, and
`lnmp db add --help`) plus **[AGENTS.md](AGENTS.md)** for the full operating
contract (SSL preconditions, exit codes, recipes).

```bash
# Force non-interactive mode (any one of these):
lnmp --yes vhost add site.com --rewrite wordpress --ssl --redirect
LNMP_ASSUME_YES=1 lnmp ssl install site.com
NONINTERACTIVE=1 lnmp db add mydb myuser --password-file /root/.lnmp-mydb.pass
```

Behavior in non-interactive mode:

- Missing or invalid **required** values exit with a sysexits code on
  **stderr** instead of hanging: `64` = bad/missing/invalid argument,
  `69` = dependency unavailable, `75` = transient (retry).
- Optional values fall back to defaults. Supplied domains, webroots, rewrite
  names, and database identifiers are validated before root-owned files or SQL
  are touched.
- acme.sh registration email is read from `ACME_EMAIL` env or `Acme_Email` in
  `lnmp.conf.local` (email is optional for Let's Encrypt).
- Composer inventory and verification close stdin, use finite timeouts, set
  `COMPOSER_ALLOW_SUPERUSER=1`, and pass
  `--no-interaction`, so `--auto` remains unattended even inside `tmux`,
  `screen`, or another inherited pseudo-terminal.

**HTTP-01 preconditions** (or issuance returns `75`): DNS `A`/`AAAA` points
here, port 80 is reachable, and the vhost serves `/.well-known/acme-challenge/`.
DNS-01 instead requires a supported provider, least-privilege TXT record
credentials (or AWS role), authoritative propagation, and compatible CAA.

## Database Management
```bash
# CLI mode
install -m 600 /dev/null /root/.lnmp-mysite.pass
printf '%s\n' 'STRONG_PASSWORD_HERE' > /root/.lnmp-mysite.pass
lnmp db add mysite myuser --password-file /root/.lnmp-mysite.pass  # Create database + user
lnmp db del mysite                    # Drop database + user
lnmp db list                          # List databases and users
lnmp db export mysite                 # Export to .sql.gz
lnmp db import mysite backup.sql.gz   # Import (supports .gz)
lnmp --yes db repair-clients           # Reconcile MariaDB/MySQL commands in PATH

# Interactive mode
lnmp db add

# Reset MySQL root password (reads from lnmp.conf.local)
lnmp reset-password
```

Fresh installs and database upgrades expose MariaDB's current `mariadb`,
`mariadb-dump`, `mariadb-check`, `mariadb-admin`, and `mariadb-import` names,
plus legacy compatibility names. After updating an existing host, run
`lnmp --yes db repair-clients` once so WP-CLI database commands work from login
shells, non-interactive SSH, and cron without a custom `PATH`.

## PHP Extensions

```bash
# Pre-install via config
PHP_Extensions_Install='redis imagick apcu swoole'

# Or manage later
sudo lnmp addons install redis
sudo lnmp addons install imagick
sudo lnmp addons uninstall swoole
sudo lnmp addons list

# Available: redis, imagick, apcu, swoole, memcached, imap

# Standalone services
sudo lnmp addons install redis-server
sudo lnmp addons install memcached-server
```

OPcache is compiled and enabled by default. OPcache JIT is intentionally left
commented out in `opcache.ini` because it can trigger runtime bugs on some
workloads and PHP extension combinations. Uncomment `opcache.jit_buffer_size`
and `opcache.jit` only after validating the workload with JIT.

## Additional Tools

```bash
lnmp upgrade plan                    # Installed/pinned version difference
sudo lnmp upgrade apply outdated     # Conservative patch-level upgrades
sudo lnmp upgrade apply php          # Explicitly approve a REVIEW transition
sudo ./tools/backup.sh [dir]         # Backup DB + sites + configs (7-day retention)
sudo ./tools/uninstall.sh            # Uninstall (backup DB + preserve sites)
sudo ./tools/uninstall.sh --reset    # Full reset for clean reinstall
```

## Directory Layout

| Path | Description |
|------|-------------|
| `/usr/local/nginx/` | Nginx installation |
| `/usr/local/nginx/conf/vhost/` | Virtual host configs |
| `/usr/local/nginx/conf/ssl/` | SSL certificates + DH parameters |
| `/usr/local/mysql/` | MySQL installation |
| `/usr/local/mysql/var/` | MySQL data (configurable) |
| `/usr/local/php/` | PHP installation |
| `/usr/local/php/etc/php.d/` | PHP extension .ini files |
| `/usr/local/redis/` | Redis (if installed) |
| `/usr/local/acme.sh/` | acme.sh (Let's Encrypt client) |
| `/home/wwwroot/` | Website files |
| `/home/wwwlogs/` | All logs (Nginx, PHP, FPM, mail) |
| `/root/.my.cnf` | MySQL root password (auto-generated) |
| `/root/lnmp-install.log` | Installation log |
| `/var/log/lnmp/` | Root-only per-run upgrade logs |
| `/var/backups/lnmp/` | Upgrade rollback copies and database dumps |

## License

MIT
