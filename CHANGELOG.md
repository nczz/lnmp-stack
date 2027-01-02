# Changelog

All notable changes to this project are documented in this file.

## v1.7.63 — 2027-01-02

### Canonical Domain Policy

- Add `lnmp vhost add --canonical-domain <declared-domain>` without overloading
  the existing HTTP-to-HTTPS `--redirect` switch. Every declared alias redirects
  with HTTP 301 while preserving the path and query string; combining both
  options reaches canonical HTTPS in one hop.
- Add transactional `lnmp vhost canonical <domain> --to <declared-domain>|--off`
  management for existing vhosts, with protected backup, full Nginx validation,
  service-health verification, and rollback.
- Keep HTTP-01 reachable on every alias, reject undeclared or wildcard
  canonical policies before mutation, refresh managed redirects during SSL
  installation and repair, and cover all four redirect modes with behavior and
  real-Nginx integration tests.

## v1.7.62 — 2026-12-31

### CrowdSec Central API Edge Identity Gate

- Require `lnmp crowdsec capi enable` to state how clients reach the host.
  With Cloudflare real-IP configured it proceeds only after the existing
  inspection passes (exit `69` otherwise); without it the command exits `64`
  unless `--direct-origin` asserts that no proxy fronts the host. Pulled
  decisions and shared signals are keyed on the address Nginx sees, so an
  unrestored proxy address would make the list ineffective and report the
  proxy as the attacker.
- Behavior change: direct-origin hosts that previously ran
  `capi enable` without flags must add `--direct-origin`. `disable` is
  unaffected.
- Refuse before the configuration lock, backup, or registration, so a refused
  command leaves no state behind.
- Make `lnmp cloudflare real-ip inspect` fail when the file has no
  `set_real_ip_from` range. Without a trusted range Nginx ignores the header
  and keeps the proxy address, so such a file must not count as verified.
- Extend `lnmp crowdsec capi status` with the edge-identity state, active
  decisions grouped by origin and scope, and the `lnmp-good-actors` allowlist.
  It queries only the local API, never the Central API. Each origin is listed
  separately because `cscli` deduplicates a combined listing without regard to
  origin, and with `--all --origin` because `cscli` otherwise omits Central API
  decisions. An allowlist lookup failure is reported as unavailable instead of
  as a missing list, and the summary is also shown to unprivileged callers that
  cannot read the root-only credentials.

## v1.7.61 — 2026-12-29

### WordPress Uploads PHP Refusal

- Return 404 for PHP-family files (`.php`, `.php[0-9]*`, `.phtml`, `.phar`,
  `.pht`, `.phps`) under `/wp-content/uploads/` in the managed WordPress
  rewrite, case-insensitively and including trailing PATH_INFO, so a file
  dropped into uploads is never passed to PHP-FPM or served as source.
- Upgrade an earlier managed hardening block in place with
  `lnmp --yes security wordpress-hardening`, preserving operator content
  outside the markers and keeping the repair idempotent.
- Cover fresh installs, in-place upgrade, and real Nginx behavior in the
  privileged systemd integration test.

### Optional CrowdSec Central API

- Add `lnmp crowdsec capi enable|disable|status` for opt-in CrowdSec Central
  API registration and Community Blocklist use. Sharing signals, pulling the
  Community Blocklist, and pulling console blocklists are separate switches.
- Keep the feature off by default: fresh installs write explicit disabled
  `online_client` and `console.yaml` values, and install, repair, and rule
  updates never register or change Central API settings.
- Apply each change as a locked, root-only backed-up transaction that restores
  configuration and credentials when restart or authentication fails, and
  remove already-pulled decisions when a pull is turned off. `disable` always
  clears pulled decisions, so a failed purge is repaired by rerunning it.
- Serialize rule updates, repair, and Central API changes on one lock so a
  rollback cannot overwrite another transaction's configuration, and report
  root-only registration state as unknown rather than absent for unprivileged
  readers.

## v1.7.60 — 2026-12-27

### Additive WordPress CrowdSec Protection

- Install CrowdSec's WordPress virtual-patching and behavioral detection
  collections alongside the existing generic AppSec and Nginx protections.
- Reconcile both WordPress collections during transactional Hub updates and
  existing-install repair so scheduled and explicit reconciliation paths adopt
  them even when the upstream index is unchanged; reject and roll back partial
  or failed migrations.
- Preserve the workload-neutral default by keeping full OWASP CRS opt-in until
  its broad anomaly rules have workload-specific false-positive tuning.

## v1.7.59 — 2026-12-20

### Existing HTTPS Certificate Reconciliation

- Rebind an existing managed HTTPS server to the certificate and key installed
  by the current `lnmp ssl install` or `lnmp ssl self` transaction.
- Preserve the transactional Nginx validation, reload, and rollback contract
  while replacing legacy certificate paths.
- Cover migration from historical `.cer`/domain-key paths to managed PEM paths.

## v1.7.58 — 2026-12-20

### ACME EC-384 Default

- Default new Let's Encrypt certificates to EC-384 after pinned acme.sh 3.1.8
  began rejecting implicit EC-256 issuance.
- Preserve the explicit `--keytype ec-256` contract with acme.sh's required
  force override while keeping ordinary issuance non-forced.
- Exercise both the recommended default and explicit legacy key paths.

## v1.7.57 — 2026-12-20

### Resource-Aware PHP OPcache

- Size fresh-install OPcache memory, interned strings, and script capacity from
  host RAM while explicitly disabling unused web-workload JIT reservation.
- Add transactional `lnmp security php-opcache` reconciliation for existing
  hosts with conflict refusal, CLI/FPM effective-state checks, graceful reload,
  protected rollback evidence, and idempotent operation.
- Exercise profile boundaries, conflict handling, rollback, fresh rendering,
  supported Ubuntu containers, and privileged Docker verification.

## v1.7.56 — 2026-12-20

### PHP FTP Capability

- Compile the standard PHP FTP extension into fresh installations to preserve
  WordPress and plugin filesystem behavior available on migrated legacy hosts.
- Assert FTP, SOAP, and sockets in the testable fresh-build capability contract.

## v1.7.55 — 2026-12-20

### Default Site Readability

- Write fresh-install default web content with explicit public read permission
  so restrictive root automation umasks cannot produce an unreadable site.
- Exercise the generated content as an unprivileged web worker in the
  installation permission gate.

## v1.7.54 — 2026-12-19

### Service Directory Permissions

- Create webroot and web-log directories with explicit traversable modes instead
  of inheriting a root automation caller's restrictive umask.
- Keep restrictive installer umasks for secrets while proving the `www` service
  account can traverse fresh-install content roots.

## v1.7.53 — 2026-12-19

### Deterministic Runtime Permissions

- Isolate every source `make install` behind an explicit `022` umask while
  preserving the caller's restrictive umask for secrets and configuration.
- Prevent root automation using `umask 077` from producing PHP and other
  runtime prefixes that service accounts cannot traverse or execute.
- Cover unprivileged runtime execution under a restrictive installer umask.

## v1.7.52 — 2026-12-19

### Effective PHP Security Baseline

- Install the managed PHP security overlay in the runtime's effective scan
  directory instead of an inactive configuration subdirectory.
- Apply and verify session upload-progress disabling and exception-argument
  privacy during PHP upgrades, including PHP-FPM reload validation and the
  existing atomic rollback path.
- Add transactional `lnmp security php-baseline` reconciliation for existing
  patched runtimes; the prior privacy command remains an equivalent name.

## v1.7.51 — 2026-12-19

### Legacy cgroup-v1 Ownership

- Verify official LNMP forking-service daemons through systemd's cgroup-v1
  hierarchy when the unified cgroup-v2 path is unavailable, retaining the same
  exact-binary and single-process requirements.

## v1.7.50 — 2026-12-19

### Legacy LNMP Adoption Safety

- Accept an official LNMP forking database wrapper only when its systemd cgroup
  contains exactly one process running the expected managed database binary;
  ambiguous or unrelated processes remain blocking.
- Select the installed PHP release-series target before inspection, allowing
  same-ABI patch upgrades to preserve and verify custom extensions while still
  blocking unmanaged extensions during a release-series migration.
- Cover both legacy service ownership and same-series custom-extension
  inspection with behavior tests.

## v1.7.49 — 2026-12-18

### Stable-Only Artifact Baseline

- Return the WP-CLI installation and upgrade target to the latest compatible
  stable 2.x release, 2.12.0, excluding 3.0.1 while its upstream-confirmed
  site-autoloader regression remains unresolved.
- Replace the lua-nginx-module 0.10.32rc8 and lua-resty-core 0.1.35rc3
  prerelease pins with the mutually compatible stable 0.10.29 / 0.1.32 pair.
- Fail the release gate when a direct version pin carries a prerelease marker
  or an artifact URL follows a moving branch, latest alias, or nightly channel.

## v1.7.48 — 2026-12-18

### Deterministic Operator Tools

- Disable acme.sh's upstream auto-upgrade setting during bootstrap and every
  managed client use, retaining the immutable 3.1.8 formal-release pin while
  preserving newer untagged clients as `AHEAD` instead of downgrading them.
- Document why WP-CLI 2.12 to 3.0.1 remains an explicit review transition:
  upstream-confirmed site autoloader regressions still break affected workloads,
  so fleet rollout requires workload-specific candidate proof.
- Cover existing-client reconciliation and fresh-client bootstrap of the acme.sh
  auto-upgrade policy.

## v1.7.47 — 2026-12-18

### PHP-Dependent Service Continuity

- Preserve the pre-upgrade active state of Nginx across PHP-FPM activation,
  including operator-owned systemd `Requires=php-fpm.service` ordering that
  propagates a PHP-FPM stop to Nginx.
- Treat failure to restore a previously active dependent service as a PHP
  deployment failure so the existing rollback transaction remains authoritative.
- Add behavior coverage for dependent-service restoration and move the
  privileged released-version fixture to v1.7.46.

## v1.7.46 — 2026-12-18

### Live-Safe PHP Build Capacity

- Size temporary PHP build swap from currently available RAM and free swap
  instead of total installed capacity, preserving memory already used by live
  services and preventing compiler OOM termination during patch upgrades.
- Extend the upgrade behavior gate with deterministic consumed-memory coverage
  and move the privileged released-version fixture to v1.7.45.

## v1.7.45 — 2026-12-18

### Coordinated Security Release

- Update Nginx stable to 1.30.9 for the 9 December security fixes, including
  request-body, TLS 1.3, header-name validation, document-root, HTTP/3/OCSP,
  and MP4 worker-memory vulnerabilities.
- Update every supported PHP patch target to the 17 December security releases:
  8.2.37, 8.3.38, 8.4.29, and 8.5.14, while retaining PHP 8.4 as the
  fresh-install series.
- Update Composer to 2.11.4 for the untrusted-project code-execution fix,
  acme.sh to 3.1.8 for certificate and deploy-hook hardening, and Memcached to
  1.6.47 for its security and stability fixes.
- Record the reviewed Nginx, PHP, Composer, and Redis findings in the generated
  CycloneDX SBOM with upstream evidence, and move the released-version
  integration fixture to the immediately preceding v1.7.44 release.

## v1.7.44 — 2026-12-15

### Noninteractive Database Verification

- Authenticate post-install database checks with the protected root defaults
  file instead of relying on `HOME`-based client discovery.
- Cover service and automation environments where `HOME` is unset, preventing
  a healthy MariaDB installation from failing final verification.

## v1.7.43 — 2026-12-14

### PHP Request Case Hardening

- Route PHP suffix case variants and unsupported generated-vhost path-info into
  a deterministic 404 while continuing to execute only canonical lowercase
  `.php`, preventing source disclosure and unnecessary WordPress/PHP work.
- Extend `lnmp --yes security php-script-guard` to reconcile recognized legacy,
  current, and unsafe case-insensitive generic handlers transactionally while
  preserving custom exact and application-specific regex locations.
- Cover fresh HTTP/HTTPS generation, idempotent existing-host repair, malformed
  input, validation rollback, final-newline preservation, and real Nginx
  behavior for existing uppercase files and missing mixed-case probes.

## v1.7.42 — 2026-12-10

### Scheduled CrowdSec Hub Updates

- Add an explicit, opt-in daily systemd timer for standalone, controller, and
  node roles, with a host-specific delay of up to six hours, persistent
  catch-up after downtime, bounded runtime, and enable/status/disable commands.
- Serialize manual and scheduled updates, probe the Hub index without stopping
  a healthy engine, and avoid service interruption and backup churn when
  managed content is already current.
- Preserve the pre-probe index before every mutation, validate required
  parsers and collections, require engine plus LAPI health after update and
  rollback, and retain root-only attempt/result/backup/index-hash evidence.
- Keep Hub-content scheduling independent from controller/node decision
  sharing and leave every existing installation disabled until explicit
  operator opt-in.

## v1.7.41 — 2026-12-10

### CrowdSec Log Acquisition

- Keep `/home` hidden inside the CrowdSec service sandbox while re-exposing
  `/home/wwwlogs` read-only, so the engine can acquire Nginx logs without
  exposing hosted application trees.
- Exercise the real systemd mount namespace and parsed acquisition metrics in
  the privileged integration harness.
- Install CrowdSec's raw syslog/non-syslog parser explicitly, allowing the
  enabled Nginx parser to consume direct `/home/wwwlogs/*.log` acquisition.
- Add an explicit, idempotent `lnmp --yes crowdsec repair` transaction for
  existing installations, with protected service/configuration/data backups,
  parser reconciliation, health verification, and complete rollback.

### Legacy ACME Repair

- Reconcile split-line legacy `server` blocks and `$scheme = http` redirects,
  preserving their redirect target while exempting HTTP-01 and adding explicit
  challenge locations to both HTTP and HTTPS servers.
- Refuse mixed HTTP/HTTPS legacy redirect blocks before mutation because the
  safe repair requires an operator-reviewed listener split.

## v1.7.40 — 2026-12-09

### WordPress Plugin Discovery Hardening

- Return 404 for standard WordPress plugin directory entry points and
  case-insensitive plugin-root `readme.txt` requests across all HTTP methods
  while preserving public plugin assets and application endpoints.
- Add `lnmp --yes security wordpress-hardening` for explicit, idempotent
  existing-host reconciliation with serialized, identity-checked atomic
  replacement, protected backups, complete Nginx validation, stable-worker
  reload verification, and signal-safe rollback.
- Cover fresh installs, operator rewrite preservation, idempotence, malformed
  markers, validation rollback, interruption rollback, symlink rejection, and
  real systemd/Nginx GET, HEAD, POST, case, query-string, and asset behavior.

## v1.7.39 — 2026-12-08

### Release Validation and Supply-chain Refresh

- Add a deterministic CycloneDX 1.6 SBOM tied to every direct artifact in
  `versions.conf`, CI consistency checks, explicit vulnerability findings, and
  a fail-closed release policy. Correct the Redis 8.12.2 assessment for
  CVE-2026-25243, CVE-2026-23631, and CVE-2026-23479 from release-blocking to
  version-scoped `not_affected` using Redis' official fixed-version matrix.
- Require `not_affected`, `false_positive`, and `resolved_with_pedigree` SBOM
  findings to include explanatory detail and an HTTPS advisory source.
- Refresh Redis to 8.12.2, CrowdSec to 1.8.3, Swoole to 6.3.1, WP-CLI to
  3.0.1, and the coherent OpenResty-tested lua-nginx-module 0.10.32rc8 /
  lua-resty-core 0.1.35rc3 / NDK 0.3.6 set with new SHA-256 pins; keep the
  WP-CLI major transition behind explicit `REVIEW`.
- Install `tzdata` explicitly so minimal Ubuntu 22.04 systems and the
  released-version upgrade fixture cannot fail during timezone setup.
- Add released-v1.7.38-to-candidate privileged upgrades on Ubuntu 22.04,
  24.04, and 26.04 with active short and throttled transfers, full
  operator-state comparison, clean systemd restart, and crash-looping-worker
  rollback injection.
- Require a socket-bearing Nginx replacement worker to retain the same PID
  across health samples before retiring the old generation.

### Optional Cloudflare Edge Protection

- Add transactional official-CIDR reconciliation for trusted visitor IPs,
  including atomic live and persistent proxy-only refresh, per-vhost
  Authenticated Origin Pulls, and a persistent dedicated-IP nftables mode that
  preserves HTTP-01 and mixed direct workloads.
- Keep CrowdSec decisions on the verified local/controller topology instead of
  automating Worker routes that cannot API-verify fail-open behavior or own
  HTTP-01 and per-vhost bypass exclusions.
- Retain a cleanup-only migration for early edge-sync deployments: remote
  Worker resources are deleted before unsupported local state, while failed
  remote cleanup preserves private recovery files and status evidence.
- Preserve pre-edge and untouched existing hosts, inspect the complete active
  Nginx configuration plus effective persisted/live firewall state, reject
  unsafe shared or hostname listeners and LAPI transport, and roll back
  Nginx/firewall mutations on failures or termination.
- Bind privileged credential and artifact consumption to descriptor-validated
  snapshots, move build artifacts to a protected root-owned cache with bounded
  resumable downloads, and make selector, vhost, SSL, CrowdSec Hub, AOP, and
  firewall changes rollback safely on signals.
- Preserve dedicated IPv4/IPv6 TLS listeners during certificate reconciliation,
  restore all Hub-managed configuration and data during rule rollback, expose
  guarded orphan-AOP recovery, and refuse vhost deletion until managed
  Cloudflare state is removed.
- Install the pinned `lua-resty-core` and `lua-resty-lrucache` runtime
  dependencies required by Lua-enabled Nginx, wire the packaged Lua 5.1 cjson
  module into the bouncer, and classify an otherwise-current Nginx as outdated
  when those runtimes need reconciliation.
- Snapshot and restore the complete Lua runtime during Nginx upgrades,
  reconcile the managed CrowdSec include for existing hosts, and require a
  stable replacement worker—not a cache helper—before committing Nginx
  security changes.
- Preserve the final non-newline-terminated Cloudflare CIDR in generated
  trusted-proxy and nftables sets. Reconcile unchanged existing proxy-only
  state, replace persistent rules atomically, keep the firewall unit active,
  and make Nginx require successful firewall activation.
- Add an amd64 Ubuntu 24.04 privileged integration harness that exercises real
  systemd services, Nginx/Lua, CrowdSec decisions and Hub updates, vhost
  rollback, AOP, and persistent nftables filtering in private container
  namespaces.


### Optional Shared CrowdSec Protection

- Add pinned CrowdSec 1.8.3 and Nginx bouncer 1.2.6 installation with
  standalone, controller, and node roles; Cloudflare remains optional.
- Add virtual-patching AppSec, maintained good-actor content, per-vhost
  enforcement bypass, ACME exclusion, private-file credentials, status,
  inspection, controller-owned immediate allowlists, and transactional Hub
  updates with verified rollback health.
- Require source-restricted default-deny UFW rules for controllers, authenticate
  node credentials before activation, expose Nginx logs read-only through the
  service sandbox, and clean interrupted fresh installations.
- Refuse unsupported architectures, non-Lua Nginx, implicit recompilation, and
  existing unmanaged CrowdSec configuration instead of risking live services.


### Shared Per-vhost Security Policy

- Add a stable Nginx policy selector with `managed`, `api`, `webhook`,
  `observe`, and `unmanaged` modes; new sites default to shared `managed`
  protection while preserving an explicit one-field opt-out.
- Add transactional `lnmp security vhost-modes` migration and
  `lnmp vhost security <domain> --mode ...` updates with full Nginx validation,
  reload health checks, protected backups, and rollback.
- Keep existing hosts unchanged until the explicit migration runs, and allow
  ordinary vhost creation to continue on installations that have not migrated.

## v1.7.38 — 2026-12-04

### Existing-host PHP Exception Privacy

- Add `lnmp security php-exception-privacy` to hide function arguments in
  production exception traces without replacing operator-owned PHP settings.
- Validate native PHP-FPM configuration, effective CLI/FPM values, and actual
  trace redaction before completion; restore and reload the previous managed
  overlay if validation or reload fails.

## v1.7.37 — 2026-12-04

### Quiet Service-log Validation

- Retain logrotate debug output as root-only backup evidence and print it only
  when validation fails, avoiding successful migration output floods.

## v1.7.36 — 2026-12-04

### Existing-host Service-log Reconciliation

- Add `lnmp security service-logs` to preserve existing log contents while
  restricting active log ownership and modes and installing the daily
  365-day rotation policy.
- Back up and retire only single-purpose overlapping `/home/wwwlogs/*.log`
  policies, refuse mixed operator policies before mutation, validate the full
  logrotate configuration, and restore metadata and policies on failure.

## v1.7.35 — 2026-12-04

### Legacy TLS Catch-all Activation

- Add the dedicated TLS catch-all include before legacy `vhost/*.conf` loading
  when it is absent, within the same transactional `nginx.conf` migration.

## v1.7.34 — 2026-12-04

### Legacy Inline Default-listener Migration

- Demote the legacy HTTP default listener embedded in `nginx.conf` before
  installing the dedicated rejecting server, preserving options such as
  `reuseport` and rolling back both files together if validation fails.

## v1.7.33 — 2026-12-04

### Existing-host Default-server Reconciliation

- Add `lnmp security unknown-host` to replace only the default HTTP and TLS
  servers with rejecting catch-alls while preserving every named vhost.
- Create the local default TLS certificate only when no pair exists, and roll
  back new files or restore previous defaults on validation or reload failure.

## v1.7.32 — 2026-12-04

### Byte-stable Security Repair

- Preserve the original final-newline state when inspecting Nginx files so an
  already-guarded legacy config is not backed up or reloaded as a false change.

## v1.7.31 — 2026-12-04

### Existing-vhost PHP Script Guards

- Add an idempotent `lnmp security php-script-guard` repair that protects only
  unguarded PHP FastCGI locations while preserving PATH_INFO and custom guards.
- Back up every changed vhost, validate and reload Nginx transactionally, and
  restore the original files when validation or reload fails.

## v1.7.30 — 2026-12-04

### Redis 8.12 Standalone Installation

- Install Redis from its source-directory core target so Redis 8.12 upgrades
  do not invoke the top-level Redis Stack module deployment or require its
  optional Rust and Python toolchains.

## v1.7.29 — 2026-12-03

### Nginx Hot-Upgrade Drain Safety

- Keep the verified new Nginx generation serving when old workers exceed the
  graceful-drain timeout, then terminate only the stale old generation.
- Require a live worker before accepting a new generation or a rollback as
  healthy.
- Restart the restored binary on failures that occur after the old master has
  entered irreversible graceful shutdown, preventing an active-but-unavailable
  service with no listening workers.

## v1.7.28 — 2026-12-03

### MySQL Security Patch Build Detection

- Read Oracle's packaged MySQL source version from `docs/INFO_SRC` when the
  client and server binaries expose only the base version.
- Accept metadata only when it is the same version or a numeric build suffix
  of the runtime binary version, preventing unrelated metadata from masking an
  outdated installation.

## v1.7.27 — 2026-12-03

### Database-Dependent Service Recovery

- Restore Nginx and PHP-FPM when stopping the database transitively stops
  project web services through systemd `Requires=` relationships.
- Treat failure to restore a previously active web service as an upgrade
  failure and include the same recovery gate in database rollback paths.

## v1.7.26 — 2026-12-03

### Protected Database Rollback Dump

- Create database pre-upgrade logical dumps with mode `0600`, rather than
  relying only on their mode `0700` parent rollback directory.
- Remove incomplete logical dumps when the dump pipeline fails or produces no
  data.

## v1.7.25 — 2026-12-03

### Firewall Deny Reliability

- Ignore unrelated Docker DROP rules when detecting whether the host INPUT
  firewall is active.
- Make `lnmp firewall deny` install a persistent IPv4/IPv6 DROP rule when the
  INPUT policy is permissive, instead of only removing an allow rule.
- Remove that explicit deny when the operator later allows the same port.

## v1.7.24 — 2026-12-03

### OpenSSL Official Security Release

- Replace the temporary OpenSSL 3.5.9 security patch set with the signed
  OpenSSL 3.5.10 release, including the 2026-12-01 CVE-2026-120666 fix.
- Keep the verified optional patch path available for future advisories whose
  fixed release artifact has not yet been published.

## v1.7.23 — 2026-12-03

### Fresh-install Production Security Baseline

- Share one PHP FastCGI policy across generated HTTP and HTTPS vhosts and
  reject nonexistent scripts before PHP-FPM execution.
- Return status 444 for unknown plain-HTTP Host values, matching the existing
  unknown-host TLS rejection without changing managed vhosts or ACME paths.
- Provision writable, non-public Nginx and PHP logs plus daily log rotation
  with a 365-day retention ceiling and daemon-safe reopen signals.
- Bind fresh MySQL and MariaDB classic listeners to IPv4 loopback and bind the
  MySQL-only X Protocol listener separately, without rewriting existing
  operator-owned database configuration.
- Hide function arguments from production PHP exception traces through the
  fresh-install managed security overlay.
- Add regression coverage across the supported Ubuntu matrix for rendered
  vhosts, unknown-host rejection, database engine compatibility, log
  permissions and retention, and the PHP security overlay.

## v1.7.22 — 2026-11-30

### Live Website Backup Reliability

- Retry a website archive once when files change during the read, retain a
  validated readable archive if the live tree remains active, and continue
  database, configuration, and offsite backup processing instead of aborting
  on GNU tar's recoverable status 1.

## v1.7.21 — 2026-11-30

### Complete November Security Baseline

- Update Nginx stable to 1.30.8 for CVE-2026-132779 and extend the embedded
  OpenSSL 3.5.9 build with the four official 3.5-branch fixes from the
  2026-11-24 advisory, covering CVE-2026-84786, CVE-2026-107494,
  CVE-2026-121482, and CVE-2026-84785 while the signed 3.5.10 artifact remains
  scheduled for 2026-12-01.
- Update the database and operator-tool security baseline to MySQL 8.4.13.1,
  MariaDB 11.4.14, Composer 2.11.3, and acme.sh 3.1.7.
- Refresh optional runtime dependencies to Redis 8.12.0, Memcached 1.6.46,
  Swoole 6.3.0, OpenResty LuaJIT 2.1-20261117, and NDK 0.3.4.
- Pin every updated immutable artifact and OpenSSL patch by verified SHA-256.

## v1.7.20 — 2026-11-21

### Upgrade State and CI Portability

- Persist the PHP previous-prefix rollback path before stopping PHP-FPM, so a state-file failure cannot strand an activated candidate without recoverable deployment state.
- Make Nginx configuration-metadata assertions portable across GNU and BSD `stat`, and keep the full warning-clean ShellCheck gate green across the Ubuntu 22.04, 24.04, and 26.04 matrix.

## v1.7.19 — 2026-11-21

### Heterogeneous Legacy-Fleet Upgrades

- Pin the latest patch releases for each supported installed PHP series (8.2.36, 8.3.37, 8.4.28, and 8.5.13) while keeping PHP 8.4.28 as the fresh-install default, preventing an automated patch run from crossing a PHP release-series boundary.
- Rebuild PHP with the live `php-config --configure-options`, active configuration root, and scan directory; support versioned legacy layouts, process-owned PHP-FPM instances whose systemd unit is inactive, PHP-only `aarch64` upgrades, and explicitly reviewed end-of-life Ubuntu hosts.
- Preserve same-ABI custom extension binaries and require exact before/after module and configuration inventories. Resolve physical extension directories before copying so two legacy prefixes that alias the same directory cannot fail with a self-copy error.
- Make Nginx replacement process-aware and atomic even when systemd does not own the live master, recover deleted-but-running masters, migrate only active legacy `ssl on/off` directives with rollback, and support low-disk and explicitly reviewed legacy-OS upgrades.
- Add regression coverage for per-series PHP selection, versioned configuration layouts, aliased extension directories, legacy Nginx configuration migration, process-aware activation, and temporary build-swap cleanup.

## v1.7.18 — 2026-11-21

### Legacy PHP Prefix Migration

- Derive the old ABI path from PHP's effective `extension_dir`, rather than its compiled default, so upgrades from legacy builds compiled under a different prefix migrate the exact active directive before rebuilding extensions.
- Verify that the effective post-migration directory equals the new compiled ABI path before any extension rebuild or PHP-FPM activation; otherwise roll back with an explicit diagnostic.

## v1.7.17 — 2026-11-21

### PHP ABI Configuration Migration

- Migrate an operator-configured `extension_dir` only when it exactly matches the previous PHP compiled ABI directory, preserving all other `php.ini` and extension tuning while allowing rebuilt modules to load after a PHP release-series upgrade.
- Capture the real `php -m` loader output in protected upgrade logs when an extension validation fails, replacing the previous post-rollback-only diagnostic.

## v1.7.16 — 2026-11-21

### Low-Memory PHP Upgrade Reliability

- Provision a non-persistent, root-only temporary swap file when a PHP source build has less than 4 GiB of combined RAM and swap, then deactivate and remove it on successful, failed, or explicit cleanup paths so constrained legacy hosts avoid compiler OOM rollback without retaining build residue.

## v1.7.15 — 2026-11-20

### Resumable Source Downloads

- Resume pinned source downloads within bounded retries so large MariaDB and other archives recover from transient TLS termination without discarding partial bytes; activation still requires the pinned SHA-256 digest.

## v1.7.14 — 2026-11-20

### Legacy Adoption and Complete OpenSSL Security Baseline

- Extend the OpenSSL 3.5 LTS patch set through the 2026-11-17 advisory with the three official fixes for CVE-2026-107493, CVE-2026-124709, and CVE-2026-35190, pinning all eight cumulative patch downloads by SHA-256 while the 3.5.10 release artifact remains unavailable.
- Add read-only `lnmp upgrade inspect` and mutation-safe `upgrade adopt` so installations from older repository revisions can verify systemd process ownership, native configuration, PHP scan paths, extensions, capacity, and versions before recording protected runtime/configuration evidence.
- Refuse upgrades before mutation when a service is not owned by the expected systemd unit and binary, live Nginx/PHP-FPM configuration is invalid, PHP needs an explicit configuration-root or scan-directory migration, or less than 5 GiB is available on a build-cache, staging, or protected-backup filesystem.
- Discover the effective PHP config and scan directories instead of assuming a template path, preserve that location when rebuilding extensions, and use the explicit production FPM config for preflight, deployment, and rollback validation.
- Stage PHP into a same-filesystem candidate prefix seeded from active configuration, verify the exact candidate version before stopping PHP-FPM, and swap the complete prefix only after compilation and installation succeed.
- Add status-tagged root-only rollback directories and `lnmp upgrade cleanup`: transient verified downloads and build trees are removed after successful or failed applies, while automatic retention prunes only expired completed backups, keeps at least three, and never removes pending, rolled-back, failed, symlinked, or unclassified backups.
- Fetch immutable OpenSSL commit patches through GitHub's API patch media type with verified digests, and add bounded download backoff so transient upstream 5xx responses fail safely before any runtime mutation instead of exhausting immediate retries.

## v1.7.13 — 2026-11-20

### Nginx and PHP Security Updates

- Update Nginx stable from 1.30.6 to 1.30.7 for the nine vulnerabilities disclosed on 2026-11-18, including the major HTTP/2 flow-control and TLS request-body issues.
- Update the active-support PHP 8.4 branch from 8.4.27 to the 8.4.28 security release, covering the 2026-11-19 PHP-FPM, session, Date, DOM, Phar, SOAP, CGI, and stream-wrapper advisories.
- Pin both upstream source archives by verified SHA-256, retain the session upload-progress restriction as defense in depth, and keep Nginx/PHP upgrades within their existing release series so they remain eligible for automated rollback-aware deployment.

## v1.7.12 — 2026-11-14

### Renewal, Self-Signed Alias, and MariaDB Client Fixes

- Keep HTTP-01 reachable after HTTPS redirects, add the challenge exception to generated 443 blocks, and provide an atomic `lnmp ssl repair` migration with root-only backups and Nginx rollback for existing vhosts.
- Make self-signed certificates copy existing vhost aliases into SANs and reconcile an existing HTTPS `server_name` instead of leaving aliases on the TLS reject catch-all.
- Expose MariaDB's current `mariadb`, `mariadb-dump`, `mariadb-check`, `mariadb-admin`, and `mariadb-import` commands alongside compatibility names during fresh installs, upgrades, and `lnmp db repair-clients`, so WP-CLI database commands work in login, SSH, and cron environments.
- Add regression coverage for ACME redirect precedence, legacy vhost migration, SAN aliases, database client reconciliation, and update CI to the Node 24-based `actions/checkout` v5.

## v1.7.11 — 2026-11-14

### Opt-in DNS-01 Certificates

- Add explicit, non-default DNS-01 issuance for Cloudflare, AWS Route53, Alibaba Cloud DNS, and DNSPod, including wildcard SANs and vhost passthrough while preserving HTTP-01 defaults.
- Parse provider credentials from root/operator-owned private files or provider environment variables, reject unknown keys/providers and insecure files, redact secrets, and harden persisted acme.sh state.
- Add actionable provider/propagation/CAA diagnostics, renewal failure handling, shell completion, agent operating contracts, and behavior tests for HTTP/DNS argument separation, wildcard validation, credential policy, vhost integration, and renewal.
- Honor the vhost `--redirect` choice in non-interactive flows instead of forcing HTTP-to-HTTPS redirects whenever `--ssl` is used.

## v1.7.10 — 2026-11-14

### Unattended Composer Probes

- Prevent root Composer version checks from blocking unattended installs or upgrades that inherit a TTY by centralizing probes with `--no-interaction`, closed stdin, explicit superuser intent, and a hard timeout.
- Report probe failures and timeouts on stderr, and cover argument, stdin, environment, parsing, and timeout behavior with regression tests.

## v1.7.9 — 2026-11-13

### WordPress PHP Policy

- Keep CLI process functions available for WP-CLI and Composer while applying a configurable, compatibility-first process-execution denylist only to the PHP-FPM `[www]` pool.
- Disable runtime extension loading with `enable_dl=Off`, reject malformed or duplicate FPM function lists, and stop disabling filesystem, logging, IMAP, and unrelated functions by default.
- Remove the dead optional pool-template copy and add generated-configuration tests for CLI/FPM separation, tuning, overrides, and invalid policy input.

## v1.7.8 — 2026-11-13

### Bug Fixes

- Initialize the PHP configuration-summary accumulator under `set -u` and cover the real `upgrade plan` summary path in behavior tests.

## v1.7.7 — 2026-11-13

### Configuration-Preserving Upgrades

- Preserve and compare active Nginx, PHP/PHP-FPM, Redis, Memcached, database, and systemd configuration during binary upgrades, retaining protected diff evidence with rollback backups.
- Preserve PHP extension INI tuning, inventory loaded modules before and after replacement, rebuild registered extensions, and reject unmanaged dynamic extensions before changing binaries.
- Define an AI-agent upgrade contract covering upstream/security alignment, configuration ownership, compatibility review, generic fixes, rollback evidence, changed-path smoke tests, and release gates.

## v1.7.6 — 2026-11-13

### CI and Compatibility

- Pass explicit install-mode defaults at optional-argument call sites and isolate upgrade-test fixtures so the warning-clean ShellCheck gate remains portable across ShellCheck releases.

## v1.7.5 — 2026-11-13

### Upgrade Safety and Compatibility

- Treat Nginx, PHP, and database release-series transitions plus Redis major-version transitions as `REVIEW`, requiring explicit selection instead of applying them through the conservative `outdated` batch.
- Add root-only per-run upgrade logs, prerequisite diagnostics, verified rollback health reporting, Redis readiness support for password-protected and custom-endpoint instances, custom Nginx module preservation checks, and rollback coverage for Nginx's dynamically linked jemalloc/LuaJIT libraries.
- Add behavior tests for historical v1.3 and v1.6 version transitions, selection safety, refusal exit codes, custom-module/Redis-endpoint handling, warning-clean ShellCheck enforcement, and an Ubuntu 22.04/24.04/26.04 CI compatibility matrix.

## v1.7.4 — 2026-11-13

### Bug Fixes

- Wait for Redis to accept commands after a service restart before deciding whether an upgrade succeeded, eliminating a startup race that caused healthy deployments to be rolled back.

## v1.7.3 — 2026-11-13

### Bug Fixes

- Build Redis 8.10 through its explicit core-only target, preventing standalone Redis upgrades from requiring the optional Redis Stack module toolchains.

## v1.7.2 — 2026-11-13

### Bug Fixes

- Keep the PECL extension registry global when upgrade tooling loads build libraries from a function, preventing `set -u` from aborting PHP upgrades before installed extensions are rebuilt.

## v1.7.1 — 2026-11-12

### Ubuntu 26.04 Validation

- Validate the complete default component path on Ubuntu 26.04.1 amd64: Nginx with the patched OpenSSL baseline, MariaDB, PHP, default PECL extensions, Composer, WP-CLI, service listeners, database queries, and upgrade inventory.
- Allow minimal Ubuntu installations without `sudo`, and explicitly install the `iproute2` and `iputils-ping` runtime tools used by verification and DNS checks.
- Set `/etc/my.cnf` to mode `0644` explicitly so a permissive caller umask cannot make MariaDB reject the configuration as unsafe.
- Recognize both current `mariadb from VERSION-MariaDB` and legacy `Distrib VERSION` client output in `lnmp upgrade plan`.
- Remove the obsolete PECL libsodium path from addon and upgrade handling. PHP 8.4 provides sodium as a built-in extension; treating it as PECL caused a false `AHEAD` result and could attempt an invalid rebuild after PHP upgrades.

## v1.7.0 — 2026-11-12

### Security and Supply Chain

- Require HTTPS and a pinned SHA-256 digest for every downloaded source archive, PHAR, installer, PECL package, OpenSSL patch, and acme.sh release; invalid cached artifacts are deleted and fetched again.
- Remove `wget --no-check-certificate`, floating Composer/WP-CLI/acme.sh installers, acme.sh auto-update, and the floating Docker installer URL. acme.sh and Docker installer updates now use repository-pinned upstream artifacts.
- Remove unused source-version declarations for libraries that are actually supplied by Ubuntu packages, avoiding a false reproducibility claim.
- Build Nginx with OpenSSL 3.5.9 plus the five official 3.5-branch fixes from the 2026-11-10 advisory while the announced 3.5.10 release artifact is unavailable.
- Enforce PHP's upstream `session.upload_progress.enabled=0` mitigation for CVE-2026-115560 on fresh installs and upgrades, include that setting in upgrade drift detection, and stop publishing the installer-generated `phpinfo.php`.
- Stop installing phpMyAdmin 5.2.3 because it has publicly disclosed vulnerabilities and no fixed release; upgrade inventory now schedules protected backup and removal of legacy web-served copies.

### Component Updates

- Nginx 1.30.4 → 1.30.6
- OpenSSL 3.5.7 → 3.5.9 plus official 2026-11-10 security patch set
- MySQL 8.4.11 → 8.4.13 LTS
- PHP 8.4.25 → 8.4.27
- Redis 8.10.1 → 8.10.3
- Memcached 1.6.33 → 1.6.45
- jemalloc 5.3.1 → 5.4.0
- Swoole 6.2.2 → 6.2.5
- Pin Composer 2.11.2, WP-CLI 2.12.0, and acme.sh 3.1.6.

### Upgrade Management

- Add `lnmp upgrade plan` for a read-only runtime-versus-target inventory, including the embedded OpenSSL security patch-set marker.
- Add `lnmp upgrade apply <component...|outdated>` for selected compilation/deployment of Nginx, PHP, database binaries, optional services, PECL extensions, and operator tools; retain `phpmyadmin` only as a legacy-removal target.
- Rebuild every installed PECL extension after a PHP upgrade; validate changed services and restore saved binaries/prefixes on deployment failure.
- Create a compressed logical database backup before a database binary upgrade; retain core rollback copies under `/var/backups/lnmp/` and the previous database prefix beside the live prefix. Database metadata migrations can be one-way, so the logical dump remains the authoritative recovery path.
- Refuse implicit optional-component installation and version downgrades, serialize apply runs with a process lock, and return exit `64` for an empty selection.

## v1.6.2 — 2026-09-25

### Bug Fixes

- Fix optional Redis 8.10 standalone service startup by disabling baked Redis Stack module `loadmodule ./modules/...` directives for the project's core-only Redis install path.
- Correct the README firewall default to match the shipped `Firewall='iptables'` configuration.

## v1.6.1 — 2026-09-07

### Bug Fixes

- Strengthen `lnmp`, `vhost`, `ssl`, and `db` help output with agent/CI rules, required arguments, validation allowlists, safe secret handling, SSL preconditions, examples, and exit-code meanings.
- Add explicit `--help` / `-h` handling for top-level and subcommand-specific help paths so automation can inspect command contracts without triggering side effects.

## v1.6 — 2026-09-07

### New Features

- **Agent-safe non-interactive tool mode** — `lnmp --yes` / `-y`, `LNMP_ASSUME_YES=1`, `NONINTERACTIVE=1`, or `Auto_Install='y'` now force `vhost`, `ssl`, and `db` subcommands to fail fast instead of blocking on prompts.
- **Automation operating contract** — Added `AGENTS.md` with required arguments, sysexits return codes, SSL issuance preconditions, and canonical non-interactive recipes.
- **Unattended acme.sh registration email** — `ACME_EMAIL` or `Acme_Email` can supply the optional Let's Encrypt account email without a prompt.

### Component Updates

- MySQL 8.4.9 → 8.4.11 LTS (generic Linux binary updated to the current official glibc 2.28 build)

### Bug Fixes

- Validate domains, aliases, rewrite rule names, webroot paths, and database identifiers before writing root-owned Nginx configs or running root database SQL.
- Build acme.sh domain arguments as an array so domain input cannot be word-split into extra acme.sh options.
- Return sysexits-style codes for missing automation inputs and transient certificate issuance failures.
- Preserve interactive prompts for optional SSL vhost/redirect updates while defaulting safely in non-interactive runs.
- Stop echoing newly supplied database user passwords to automation logs.
- Avoid exposing the configured MySQL root password in `mysql` / `mysqldump` process arguments by using a temporary 0600 defaults file.

## v1.5 — 2026-09-07

### New Features

- **`lnmp addons` subcommand** — Manage PHP extensions and optional Redis/Memcached services through the installed `lnmp` command.
- **PECL IMAP support for PHP 8.4** — IMAP is now installed as a PECL extension. Existing `Enable_PHP_Imap='y'` overrides are treated as a compatibility alias and queue the `imap` PECL extension during full installs.
- **Memcached systemd service** — `lnmp addons install memcached-server` now installs, enables, and starts a localhost-only Memcached service instead of only installing the binary.

### Component Updates

- PHP 8.4.24 → 8.4.25 (bug fix)

### Bug Fixes

- Add the missing `--with-imap=/usr` configure flag required to build the PECL IMAP extension against Ubuntu's c-client package.
- Install `libsasl2-dev` before compiling PHP with LDAP SASL support enabled by default.
- Make addon dependency installs wait for apt/dpkg locks and fail fast on package installation errors.
- Make the Vim mouse override survive Ubuntu's later `defaults.vim` loading while preserving Vim defaults.

## v1.4 — 2026-09-04

### New Features

- **`lnmp firewall` subcommand** — Manage the firewall after installation without editing config files. Supports `status` (show type, state, open ports), `on` / `off` (enable/disable with default rules), `allow <port>` / `deny <port>` (open/close a port), and `list` (full rule listing). IPv4 and IPv6 rules are managed together, changes are persisted automatically, and operations are idempotent (already-active or already-allowed states are warnings, not errors).
- **iptables firewall enabled by default** — New installs automatically configure iptables to allow SSH, HTTP, and HTTPS while denying all other inbound traffic, instead of leaving the server exposed. Override with `Firewall='n'` (disable) or `Firewall='ufw'` in `lnmp.conf.local`.
- **IPv6 firewall rules** — Firewall setup now applies matching rules for IPv6 alongside IPv4.
- **Ubuntu 26.04 LTS support** — Ubuntu 26.04 is now a supported target with correct defaults. On 26.04 the database engine defaults to MariaDB (Oracle's MySQL 8.4 binary tools require libraries not available on 26.04).

### Component Updates

All component versions bumped to latest stable; every download URL verified reachable (HTTP 200).

- Nginx 1.30.3 → 1.30.4
- PHP 8.4.22 → 8.4.24 (security)
- MariaDB 11.4.5 → 11.4.13 (LTS)
- Redis 7.4.2 → 8.10.1 (core-only build)
- curl 8.12.1 → 8.21.0 (security)
- PCRE2 10.44 → 10.47
- jemalloc 5.3.0 → 5.3.1
- libzip 1.11.2 → 1.11.4
- Swoole 6.2.1 → 6.2.2
- memcached extension 3.3.0 → 3.4.0
- phpMyAdmin 5.2.2 → 5.2.3
- ImageMagick 7.1.2-25 → 7.1.2-30 (download URL moved to GitHub releases; old URL returned 404)
- freetype 2.13.3 → 2.14.3 (switched to mirror URL; main host returned 502)

### Bug Fixes

- **SSL / acme.sh multi-domain issuance** — Fix several problems in the SSL flow: the "add more domains" prompt was unreachable, `acme.sh --issue` returning exit 2 (certificate already exists) was wrongly treated as a fatal error, non-interactive (piped) runs crashed on read prompts (now auto-applies the SSL vhost and HTTP→HTTPS redirect), and the HTTP→HTTPS redirect was inserted at every `index` line instead of only the first `server` block.
- **vhost SSL argument quoting** — Multi-domain SSL arguments are now passed via a bash array, preventing literal quotes from being forwarded to acme.sh (which previously caused a `400 Request payload did not parse as JSON` from Let's Encrypt).
- **acme.sh IDN false positive** — Added the `idn` command to base dependencies so acme.sh no longer fails certificate issuance for domains containing hyphens.
- **pipefail-safe extension checks** — Replaced `grep -q` with `grep >/dev/null` in the `php -m` extension checks. Under `set -o pipefail`, `grep -q` could close the pipe early and trigger a SIGPIPE (exit 141) in the producer, causing loaded extensions to be misreported as missing.
- Install PCRE2 headers required to compile Nginx.
- Install ICU headers required to build the PHP `intl` extension.
- Fix apt update and package install ordering on Ubuntu 26.04.
- Harden installer summary probes against errors during the final report.

### Other Changes

- OPcache JIT is now disabled by default (`opcache.jit` and `opcache.jit_buffer_size` left commented) because it can trigger runtime bugs on some workloads and extension combinations. Enable manually after validating your workload.
- Modern Nginx MIME types installed by default (adds `.mjs`, `.webmanifest`, `.wasm`, source maps, JSON-LD, modern images, fonts, audio, and video).
- Optional IPv6 `listen` directives left commented in the default server block.

## v1.3 — 2026-04-11

### New Features

- **`--resume` flag** — Continue installation after failure without starting over. Completed steps (nginx/mysql/php/tools) are tracked and skipped on resume.
- **Pre-flight environment conflict detection** — Scans `/usr/local` for libraries that conflict with apt-installed packages (iconv, libssl, libxml2, libcurl, etc.). Auto-backup and removal in `--auto` mode, interactive prompt otherwise.
- **Hardened compile paths** — `PKG_CONFIG_PATH` explicitly set to system paths before PHP/Nginx configure to prevent `/usr/local` contamination.

### Bug Fixes

- Fix iconv detection: scan both header (`iconv.h`) and library (`libiconv.so`) separately since they have different names.
- Fix WP-CLI install failure when `/usr/local/bin/wp` is a broken symlink.
- Fix service start failure (e.g. port conflict) aborting the entire installation — now logs warning and continues.
- Fix vhost list missing column headers.
