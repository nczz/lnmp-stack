# AGENTS.md — Operating Contract for AI Agents & Automation

This file tells an automated caller (AI agent, CI pipeline, cloud-init,
Terraform, `ssh host 'cmd'`) how to drive the `lnmp` tooling **without getting
stuck on interactive prompts**, and how to satisfy the preconditions for a
successful SSL certificate issuance.

Everything here is fully compatible with human/manual use: the same commands
still prompt interactively when run from a real terminal.

---

## 1. Non-interactive execution model

Every `lnmp` subcommand decides whether to prompt using `is_interactive()`
(defined in `lib/common.sh`). A command runs **non-interactively** (never
blocks on `read`) when ANY of these is true:

| Trigger | How to set |
|---------|-----------|
| stdin is not a TTY | automatic under `ssh host 'cmd'`, pipes, CI |
| `LNMP_ASSUME_YES=1` | `export LNMP_ASSUME_YES=1` or `lnmp --yes ...` |
| `NONINTERACTIVE=1` | `export NONINTERACTIVE=1` |
| `Auto_Install='y'` | set in `lnmp.conf.local` |

> Belt-and-suspenders: `[[ -t 0 ]]` alone is unreliable for CI/agent runs
> (stdin may be neither a TTY nor a pipe). Always pass `--yes` **or** export
> `LNMP_ASSUME_YES=1` when driving `lnmp` from an agent, so behavior is
> deterministic regardless of how stdin is wired.

In non-interactive mode, a missing or invalid **required** value is a hard
error (exit `64`) written to **stderr** — it never silently hangs.

Every third-party probe that can prompt when it inherits a TTY MUST
independently disable interaction, close stdin with `</dev/null`, and enforce a
bounded timeout. Setting `Auto_Install`, `--yes`, or `NONINTERACTIVE` is not
sufficient when the child program implements its own prompts. Composer probes MUST use
`composer_version`, which also sets `COMPOSER_ALLOW_SUPERUSER=1`; agents MUST
NOT invoke the Composer PHAR directly for inventory or verification.

Several behavior tests deliberately inject `SIGINT` or `SIGTERM` into nested
shells to prove transactional rollback. An automation agent MUST NOT run those
tests in the controller's own foreground process session: a foreground executor
can interpret the injected signal as cancellation and terminate the agent
session. Run each signal-injection test under a new OS session (`setsid`) or
inside a disposable container, then wait for and inspect that isolated runner.
Never `source` or `exec` a signal-injection test from the controller shell.

The signal-injection tests are `tests/crowdsec_test.sh` and
`tests/security_wordpress_test.sh`. Every other agent-run check follows the
same rules, so one session never ends mid-task:

- Run the whole `tests/*_test.sh` suite, ShellCheck, and the Ubuntu matrix in a
  disposable container (`docker run --rm`, repository mounted read-only and
  copied inside), never in the controller shell. Inside the container, start
  each signal-injection test with `setsid bash tests/<name>_test.sh`.
- `tests/crowdsec_test.sh` needs `flock` and exits `69` on macOS; run it in
  the Ubuntu container instead of treating that exit as a product failure.
  `tests/ubuntu_compatibility_test.sh` requires `EXPECTED_UBUNTU`.
- Start any command expected to run longer than about one minute in the
  background and wait on that job, or use the remote watcher for remote state
  (`gh run watch <id> --exit-status`). Never poll with `sleep` loops,
  `pgrep`, or repeated status calls.
- Send no `kill`, `pkill`, or signal to a process this session did not start.
  Clean up only the containers and temporary files you created.

### Global flag

```bash
lnmp --yes <subcommand> ...   # or: lnmp -y <subcommand> ...
```

`--yes` / `-y` may appear anywhere on the line; it is stripped and exported as
`LNMP_ASSUME_YES=1` to every subcommand.

Automation can inspect the command contract without side effects:

```bash
lnmp --help
lnmp vhost add --help
lnmp ssl --help
lnmp ssl install --help
lnmp db --help
lnmp db add --help
lnmp upgrade --help
lnmp upgrade inspect
lnmp upgrade plan
lnmp cloudflare --help
```

Input allowlists are intentionally strict before root-owned files or root SQL
are touched:

- primary domains: ordinary ASCII/punycode DNS names; only DNS-01 certificate
  SANs may use one left-most wildcard (`*.example.com`)
- database and database-user names: `A-Z`, `a-z`, `0-9`, `_`, max 64 chars
- custom webroots: absolute paths without spaces or shell/Nginx metacharacters
- rewrite rules: installed rewrite basename, e.g. `wordpress`, `laravel`, `none`

---

## 2. Exit codes (sysexits.h convention)

Branch on these instead of parsing text:

| Code | Meaning | Typical cause |
|------|---------|---------------|
| `0`  | success | — |
| `64` | `EX_USAGE` — bad/missing argument | required or validated value not supplied / invalid in non-interactive mode |
| `69` | `EX_UNAVAILABLE` — dependency/credential missing | acme.sh, DNS hook, DNS credentials, or mysql client unavailable |
| `75` | `EX_TEMPFAIL` — transient, safe to retry | ACME validation, DNS provider API/propagation/CAA, or port 80 failure |

`75` specifically means "retry later after fixing the environment" — the
command itself is fine.

---

## 3. SSL certificate issuance — preconditions (READ BEFORE ISSUING)

`lnmp ssl install` and `lnmp vhost add --ssl` use Let's Encrypt through the
repository-pinned acme.sh client. **HTTP-01 remains the default.** DNS-01 is an
explicit extension selected with `--challenge dns`; agents MUST NOT silently
change challenge type.

### HTTP-01

All names MUST resolve to this host, share the selected webroot, and be served
by an existing port-80 vhost at `/.well-known/acme-challenge/`. Port 80 MUST be
reachable from the internet even when the final site redirects to HTTPS.

```bash
dig +short <domain> A
dig +short <domain> AAAA
lnmp firewall allow 80
```

Managed HTTPS redirects MUST use a server-level request-URI guard that excludes
`/.well-known/acme-challenge/` before returning 301. They MUST NOT use an
unconditional server-level return, and MUST NOT add a second `location /`
because rewrite includes such as WordPress may already own that location.
Both port-80 and port-443 managed server blocks MUST expose an explicit
`^~ /.well-known/acme-challenge/` exception.
After updating project code on a previously provisioned host, agents MUST run:

```bash
lnmp --yes ssl repair
```

The repair is idempotent. It backs up every changed vhost under
`/var/backups/lnmp/`, runs `nginx -t`, reloads only valid configuration, and
restores the originals if validation or reload fails. Agents MUST report the
printed backup path. `lnmp ssl renew` performs the same repair before renewal.

### DNS-01

DNS-01 supports wildcard SANs and does not require a vhost, port 80, or A/AAAA
records pointing to this server. It MUST use one of the allowlisted API hooks:
`dns_cf`, `dns_aws`, `dns_ali`, or `dns_dp`. Manual DNS mode is prohibited
because it cannot renew unattended.

Provider credentials MUST be least-privilege TXT record credentials. Supply
them as provider environment variables or an absolute `--dns-credentials`
file containing literal, unquoted `NAME=value` records. That file MUST be a
non-symlink regular file owned by the operator with no group/other access
(mode `600` recommended). Credentials MUST NOT appear in command arguments,
logs, commits, issue comments, or agent output.

| Hook | Required credential source |
|------|----------------------------|
| `dns_cf` | `CF_Token`; optional `CF_Account_ID`, `CF_Zone_ID` |
| `dns_aws` | `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY`, or ECS/EC2 IAM role |
| `dns_ali` | `Ali_Key` + `Ali_Secret` |
| `dns_dp` | `DP_Id` + `DP_Key` |

Before concluding that DNS-01 is broken, distinguish API authentication,
TXT create/delete permission, authoritative propagation, CAA policy, and CA
rate limits. Exit `69` means the client/hook/credential is unavailable; exit
`75` means issuance or renewal can be retried after correcting the environment.
Never loop blindly.

### Optional Cloudflare origin controls

Cloudflare is never a prerequisite for local CrowdSec, per-vhost policy, SSL,
or direct-origin service. Existing hosts are unchanged. Before trusted real-IP
handling, operators MUST run `lnmp --yes security vhost-modes`; the updater
MUST refuse an unmigrated layout. AOP and proxy-only never install the selector.

Run `lnmp --yes cloudflare real-ip update` before trusting
`CF-Connecting-IP`. The updater downloads
Cloudflare's official IPv4 and IPv6 ranges over bounded HTTPS, rejects
incomplete/private/duplicate/overlapping data, validates the complete Nginx
configuration, reloads only a healthy service, and restores the prior file on
failure or termination. If proxy-only is active, live and persistent nftables
sets are refreshed in the same transaction. It does not require an API token
and does not restrict direct access by itself.

Authenticated Origin Pulls are per-vhost:

```bash
lnmp --yes cloudflare aop enable site.example.com \
  --ca-file /root/cloudflare-origin-pull-ca.pem
```

Configure the matching edge-side certificate first. AOP changes exactly one
named HTTPS server and rolls it back on failed validation, reload, or
termination. It MUST NOT be assumed to protect other vhosts. Disable a
vhost's proxy-only listener before removing the AOP policy it requires.
If an interrupted or manual change left only the managed CA behind, run
`lnmp --yes cloudflare aop cleanup <domain>`. Cleanup MUST refuse an active
Nginx reference, an active managed marker, or proxy-only state whose dependency
cannot be disproved; it preserves a protected rollback copy.

`lnmp --yes cloudflare proxy-only enable --listen IP:443` is stronger and must
be used only on a dedicated exact-address listener. It inspects the complete
active Nginx configuration, rejects service-bearing wildcard/shared HTTPS
listeners and any selected vhost without complete managed AOP, installs a
persistent dedicated nftables table after standard firewall loaders, and
leaves port 80 untouched for HTTP-01. Mixed Cloudflare/direct HTTPS workloads
require separate origin addresses.

Cloudflare Worker route deployment is deliberately not automated. The
supported Cloudflare API cannot set or verify route fail-open behavior, and
the pinned CrowdSec Worker bouncer cannot own the no-script exclusions needed
for HTTP-01 and `observe`/`unmanaged` vhosts. Agents MUST NOT deploy it and
claim equivalent per-vhost or availability guarantees. Shared decisions stay
on the local Nginx bouncer and CrowdSec controller/node topology; Cloudflare
WAF policy is independently operator-managed.
Previously deployed edge-sync installations MUST be retired with
`lnmp --yes cloudflare edge-sync cleanup`. The cleanup MUST remove remote
Worker resources before deleting its private local config and binary. If
remote deletion fails or is interrupted, local recovery files and protected
status evidence MUST remain and the prior enabled/active unit state MUST be
restored and verified. Fix API/LAPI access and rerun cleanup rather than
deleting those files manually.

---

## 4. Registration email for acme.sh

Email is **optional** (Let's Encrypt uses it only for expiry notices), but
supplying it lets acme.sh install and register with zero prompts. Resolution
order (first non-empty wins):

1. `ACME_EMAIL` environment variable
2. `Acme_Email='...'` in `lnmp.conf.local`

```bash
# Either:
export ACME_EMAIL="admin@example.com"
# Or persist in lnmp.conf.local:
echo "Acme_Email='admin@example.com'" >> lnmp.conf.local
```

If no email is found in non-interactive mode, acme.sh is installed **without**
one (still works). Best practice for agents: set `Acme_Email` once in
`lnmp.conf.local`.

---

## 5. Canonical non-interactive recipes

### Provision a WordPress site with SSL in one shot (recommended)
```bash
export LNMP_ASSUME_YES=1
export ACME_EMAIL="admin@example.com"          # optional but recommended

# Preconditions: DNS for site.example.com already points here; port 80 open.
lnmp vhost add site.example.com --domains "www.site.example.com" \
  --rewrite wordpress --ssl --redirect \
  --canonical-domain site.example.com
```
This creates the vhost, issues the LE cert (webroot), installs it, injects the
443 server block, and adds the HTTP→HTTPS 301 redirect.

The generated WordPress rewrite returns 404 for the standard plugin directory
entry points, every plugin-root `readme.txt`, and every PHP-family file under
`wp-content/uploads` (`.php`, `.php[0-9]*`, `.phtml`, `.phar`, `.pht`, `.phps`,
with or without trailing PATH_INFO), for all HTTP methods, while leaving plugin
assets and ordinary uploads available. Reconcile an existing installation
explicitly; the same command upgrades an earlier managed block in place:

```bash
lnmp --yes security wordpress-hardening
```

The repair preserves the remaining operator rewrite, backs up the changed file,
validates the complete Nginx configuration, waits for a stable replacement
worker, and rolls back on validation, reload, or interruption failure. It does
not cover a custom `WP_PLUGIN_URL`; configure that nonstandard URI explicitly
instead of assuming the filesystem path.

### Issue / (re)install a cert for an existing vhost
```bash
lnmp --yes ssl install site.example.com
# multi-domain SAN cert (all names must point here and share the webroot):
lnmp --yes ssl install site.example.com --domains "www.example.com"
```

### Issue a wildcard certificate with DNS-01
```bash
install -d -m 700 /etc/lnmp
install -m 600 /dev/null /etc/lnmp/cloudflare-dns.env
printf '%s\n' 'CF_Token=REPLACE_WITH_ZONE_SCOPED_TOKEN' \
  > /etc/lnmp/cloudflare-dns.env
lnmp --yes ssl install site.example.com --domains "*.site.example.com" \
  --challenge dns --dns-provider dns_cf \
  --dns-credentials /etc/lnmp/cloudflare-dns.env
```

The primary name remains non-wildcard so certificate paths and vhost ownership
stay deterministic. acme.sh saves renewal state under `/usr/local/acme.sh`;
LNMP enforces mode `700` on that home and `600` on its configuration files.

### Reconcile an existing host after a project update
```bash
lnmp --yes ssl repair
lnmp --yes db repair-clients
lnmp upgrade plan
```

For a full install, set `Enable_Fail2ban='y'`. On an existing host, the
explicit reconciliation command is itself the enablement authorization:

```bash
lnmp --yes security fail2ban
# Or select a thresholded WordPress signal log without embedding a site path in
# the project:
lnmp --yes security fail2ban --mdt-log /absolute/path/to/.mxp-fail2ban.log

```
`--mdt-log` overrides the desired path for that invocation only. Persist
`Fail2ban_MDT_Log` in `lnmp.conf.local` when subsequent bare reconciliations
must retain the MDT jail. An empty desired path removes only the managed MDT
jail and filter.

The command owns only `jail.d/lnmp*.local` and the matching
`filter.d/mxp-wordpress-direct-file.conf`; it preserves `jail.local` and
operator-owned jails. It validates the complete Fail2ban configuration,
restarts only after validation, and restores managed files on failure. The MDT
jail intentionally accepts only `route=direct`; Cloudflare client IPs require
an edge-capable action rather than a host-firewall ban.

The database repair exposes current MariaDB client names required by WP-CLI
(`mariadb`, `mariadb-dump`, `mariadb-check`) plus admin/import and legacy
compatibility names. Fresh installs and database upgrades do this
automatically; existing installations require the explicit one-time repair.

`lnmp ssl self <domain>` copies aliases from the existing vhost into both
certificate SANs and the HTTPS `server_name` by default. Use `--domains` to
explicitly select names when no vhost exists or to override detected aliases.

### Inventory and apply pinned security upgrades
```bash
# Read-only inventory; safe in monitoring/CI.
lnmp upgrade plan

# Explicit selection:
lnmp --yes upgrade apply nginx php

# Every installed component marked OUTDATED; optional missing components stay absent.
lnmp --yes upgrade apply outdated
```

`apply` never downgrades a component whose runtime version is ahead of the
repository target. Core upgrades keep rollback copies under
`/var/backups/lnmp/`. A database upgrade additionally requires
`/root/.my.cnf`, creates a compressed logical dump before stopping the service,
and retains the previous binary prefix beside the live prefix for atomic
rollback.

### Create a database + user
```bash
install -m 600 /dev/null /root/.lnmp-mydb.pass
printf '%s\n' 'STRONG_PASSWORD_HERE' > /root/.lnmp-mydb.pass
lnmp --yes db add mydb myuser --password-file /root/.lnmp-mydb.pass
```
The password file MUST be readable only by root/the operator (for example
mode `600`). The first line is used as the account password and is not echoed
back to stdout/stderr, so automation logs do not retain database credentials.


### Import a database
```bash
lnmp --yes db import mydb /path/backup.sql        # also accepts .sql.gz
```

### Remove things
```bash
lnmp --yes vhost del site.example.com     # webroot is preserved
lnmp --yes db del mydb                     # also drops the mydb@localhost user
```

---

## 6. Required arguments in non-interactive mode

When you cannot prompt, these MUST be passed as arguments or the command exits `64`:

| Command | Required args |
|---------|---------------|
| `vhost add <domain>` | `<domain>`; DNS-01 additionally requires `--ssl --challenge dns --dns-provider <hook>` and provider credentials/role |
| `vhost del <domain>` | `<domain>` |
| `vhost canonical <domain> --to <declared-domain>\|--off` | `<domain>` and exactly one policy action; `--to` must name an existing non-wildcard `server_name` |
| `ssl install <domain>` | `<domain>`; DNS-01 additionally requires `--challenge dns --dns-provider <hook>` and provider credentials/role |
| `ssl revoke <domain>` | `<domain>` |
| `ssl self <domain>` | `<domain>` |
| `db add <name> [user] --password-file <file>` | `<name>` and a root/operator-only password file (user defaults to name) |
| `db del <name>` | `<name>` (user is dropped too, no confirmation prompt) |
| `db import <name> <file>` | `<name>` and an existing `<file>` |
| `db export <name>` | `<name>` |
| `cloudflare aop enable <domain> --ca-file <file>` | one managed domain and an absolute CA certificate path |
| `cloudflare aop disable <domain>` | one domain with managed AOP enabled |
| `cloudflare aop cleanup <domain>` | one domain with an orphan managed AOP CA and no active Nginx/proxy-only dependency |
| `cloudflare proxy-only enable\|disable --listen <IP>:443` | one explicit non-loopback origin address on port 443 |
| `upgrade apply <selection>` | `outdated`, `all`, or one or more component names; an empty selection exits `64` |

HTTP-01 remains the default. Optional values fall back safely, but supplied
domains, webroots, rewrites, challenge settings, providers, propagation waits,
canonical domains, and secret files MUST pass the allowlists and
ownership/mode checks above. `--canonical-domain` never adds an implicit DNS
name or certificate SAN: declare every accepted name with `--domains`.
Canonical redirects preserve the path and query string, exempt HTTP-01, and
compose independently with the HTTP-to-HTTPS `--redirect` switch. Existing
vhosts use the backed-up, validation-gated `lnmp --yes vhost canonical`
transaction to change or disable the policy.

---

## 7. Upgrade safety contract

`lnmp upgrade plan` and `lnmp upgrade inspect` are read-only and do not require
root. `inspect` verifies systemd process ownership, native configuration tests,
effective PHP config/scan paths, extensions, capacity, and the version plan.
For an installation created by an older repository revision, run
`lnmp --yes upgrade adopt` only after inspect passes. Adoption records actual
runtime versions and a protected manifest; it MUST NOT rewrite active runtime
or application files.

`apply` requires root and accepts these component names:

```text
nginx php db redis memcached composer wp-cli acme
ext:redis ext:imagick ext:apcu ext:swoole ext:memcached ext:imap
phpmyadmin (legacy vulnerable deployment removal only)
```

`outdated` and `all` mean the same conservative operation: upgrade only
installed patch-level components marked `OUTDATED`. They do not install
missing optional components and do not apply items marked `REVIEW`.
Nginx/PHP/database release-series transitions, Redis major-version transitions,
and WP-CLI major-version transitions are marked `REVIEW`; automation must name
those components explicitly after application compatibility has been
assessed. A selected
`AHEAD` component is rejected rather than downgraded.

Every apply run MUST pass the pre-mutation service-ownership, native-config,
PHP config-root/scan-dir, extension, and capacity gates. At least 5 GiB MUST
be free on every filesystem holding the repository build cache, `/usr/local`
staging area, or protected backup directory. Each run creates a root-only log
under `/var/log/lnmp/`. Core rollback copies remain under `/var/backups/lnmp/`,
carry an explicit lifecycle status, and rollback service health is reported as
completed or failed. The legacy `phpmyadmin` target
creates a root-only backup and removes the web-served copy; the current
upstream release has no complete security fix. For database changes, preserve
both the logical dump and previous binary prefix until application checks
pass. Binary rollback is best-effort after database metadata migration; the
logical dump remains the authoritative recovery path.

Source archives and extracted build trees under the dedicated root-owned
`/var/cache/lnmp/src` tree are transient and MUST be removed after every apply,
including failures. `lnmp upgrade cleanup --dry-run` previews cleanup;
`cleanup` removes transient cache and only expired
backups marked `completed`, retaining at least the newest three. It MUST NOT
remove pending, rolled-back, rollback-failed, symlinked, or unclassified legacy
backups. Required rollback evidence remains root-only until its observation
window expires; it is not temporary residue.

## 8. Configuration-preserving upgrade and agent collaboration contract

An upgrade is complete only when the component version, active configuration,
loaded capabilities, service health, and application-facing behavior are all
accounted for. Replacing a binary while silently resetting tuning is a failed
upgrade.

### Configuration ownership

| Class | Examples | Required behavior |
|-------|----------|-------------------|
| Operator-owned active configuration | `php.ini`, `php-fpm.conf`, `php-fpm.d/*`, non-security `php.d/*`, Nginx/Redis configs, `/etc/my.cnf`, service overrides | Preserve content, mode, owner, and group. Never replace it with a repository template during upgrade. |
| Project-managed security overlay | `php.d/99-lnmp-security.ini` | May be updated to the pinned security baseline; record the change in the protected configuration diff. |
| Fresh-install template | files under `conf/` and `systemd/` | Generate defaults only for a fresh install. An upgrade may use them for comparison, but must not overwrite operator tuning. |
| Binary-owned sample/default | `*.default` emitted by upstream `make install` | Not active configuration. Do not mistake a changed sample for a successful migration. |

The PHP upgrader builds and installs into a same-filesystem candidate prefix
without stopping the active service, seeds that candidate from the active
configuration, verifies its exact target version, and only then stops PHP-FPM
for the prefix swap. It preserves the active PHP/FPM configuration and
extension INI files and writes before/after module inventories. A same-series
patch retains the compatible extension ABI directory, including unmanaged
custom modules, and requires an exact loaded-module match. A reviewed
release-series transition rebuilds every installed extension supported by
`lib/extensions.sh`; an unknown dynamic extension blocks that transition
before binaries change. An agent must add pinned source, checksum,
dependencies, build options, and tests to the extension registry rather than
discarding it. A release-series transition may migrate only the effective
`extension_dir` and managed security overlay; a same-series patch must preserve
active configuration byte-for-byte.

For the repository's single managed `[www]` pool, fresh installs MUST keep CLI
`disable_functions` empty for WP-CLI/Composer, set `enable_dl=Off`, and apply
the configurable `PHP_FPM_DISABLE_FUNCTIONS` list only through the FPM pool's
`php_admin_value`. The compatibility-first default blocks process creation:
`exec,passthru,shell_exec,system,popen,proc_open,pcntl_exec,pcntl_fork`.
Agents MUST NOT add filesystem, logging, socket, or IMAP functions to the
global default without an explicit workload requirement and plugin smoke.
Changing this list on an existing host is a reviewed configuration migration,
not a package upgrade: back up the active file, preserve CLI behavior, run
`php-fpm -t`, exercise backup/media/mail/security plugins, and roll back on any
undefined-function failure.

Nginx, Redis, Memcached, and database upgrades snapshot their active
configuration and service unit where applicable, compare it before service
activation, and retain protected diff evidence with the rollback backup.

### Mandatory agent workflow

An AI agent changing versions or running an upgrade MUST:

1. **Inventory reality before editing.** Run `lnmp upgrade inspect` and
   `lnmp upgrade plan`; record OS and architecture, runtime versions, active
   service units and process ownership, install/data paths, Nginx `-V`, PHP
   `--ini`/`-m`/`php-config --configure-options`, configured PHP extension
   directives, database engine/data directory, and Redis endpoint. Never infer
   these from repository defaults. Older project installations MUST be adopted
   only after inspect passes.
2. **Align against primary information.** Check the upstream lifecycle page,
   release notes, migration guide, and security advisories for every changed
   release series. Update `versions.conf` with an immutable HTTPS artifact and
   verified SHA-256. Record the security review date; never claim permanent
   “no CVEs.”
3. **Classify configuration ownership.** Identify operator-owned files,
   project-managed overlays, generated files, custom modules/extensions, and
   secret-bearing files before mutation.
4. **Plan compatibility explicitly.** Same-series patches may be `OUTDATED`.
   Release-series transitions stay `REVIEW` until application and data
   compatibility are assessed. Unknown modules or architecture gaps block the
   run; they are not silently removed.
5. **Use the repository path.** Fix generic upgrade code and tests first. Never
   leave a host-only command, edited binary, ad-hoc config rewrite, or
   hostname-specific workaround as the delivered solution.
6. **Capture rollback evidence.** Preserve binaries/prefixes, active
   configuration, version state, module inventory, and database logical dump
   where applicable. Logs and diffs must remain root-only.
7. **Verify effective behavior after deployment.** Compare protected
   configuration and loaded modules, run native config tests, restart and
   check readiness, exercise HTTP/database/cache paths, and run an
   application-specific smoke for every hosted workload affected by a
   release-series change.
8. **Fail safely and clean deliberately.** On an unexplained difference,
   missing capability, failed migration, or failed smoke, stop and roll back.
   Report the exact backup, config diff, and run log. Do not suppress the error
   or weaken validation. Remove transient downloads/build trees after every
   phase; preserve protected rollback evidence until its retention gate passes,
   then prune it with the documented cleanup command.
9. **Release only proved behavior.** Run syntax and warning-clean ShellCheck,
   behavior tests, the supported Ubuntu matrix, and a real changed-path smoke.
   Update README/CHANGELOG, then commit, tag, push, publish, and confirm CI.

For a PHP upgrade, the expected alignment is concrete:

- Fresh installs equal `PHP_VER`; upgrades equal the `PHP_<series>_VER` target
  selected from the installed release series in `versions.conf`.
- Every previously loaded module remains loaded. Same-series patches preserve
  compatible custom extension binaries; reviewed ABI transitions rebuild every
  project-supported dynamic extension.
- `php.ini`, `php-fpm.conf`, pool files, extension tuning, and the PHP-FPM
  systemd unit retain their pre-upgrade content and metadata, except for an
  explicitly permitted ABI-path/security migration during a reviewed
  release-series transition.
- `php-fpm -t`, service readiness, exact module/configuration comparison, and
  application smoke all pass.

## 9. CrowdSec shared-protection automation

CrowdSec is optional and independent of Cloudflare. Installation requires an
existing Lua-enabled Nginx build; automation MUST NOT silently recompile or
replace Nginx to satisfy that prerequisite. The pinned engine release is
x86_64-only, and unsupported architectures MUST stop with exit `69`.
Existing installations MUST run `lnmp --yes security vhost-modes` explicitly
before CrowdSec installation. CrowdSec automation MUST refuse an unmigrated
layout rather than alter Nginx as a side effect of a later failed install.

```bash
lnmp --yes crowdsec install --role standalone
lnmp --yes crowdsec install --role controller --listen 10.0.0.5:8080 \
  --controller-node 10.0.0.8/32
lnmp --yes crowdsec install --role node \
  --lapi-url http://10.0.0.5:8080 \
  --machine-credentials /root/node-machine.yaml \
  --bouncer-key-file /root/node-bouncer.key
```

Node machine credentials and bouncer keys MUST be supplied only through
operator-owned, non-symlink files with no group/other access. They MUST NOT
appear directly in arguments, logs, commits, or agent output. Node LAPI URLs
MUST use IP literals, and the machine credential URL MUST match the selected
LAPI. Authentication probes MUST disable curl user configuration and proxies.
Installation MUST authenticate both credential sets before enabling Nginx
enforcement. A controller listener MUST use a non-loopback private/VPN address
and one or more private/VPN `--controller-node` CIDRs; public, loopback,
link-local, and all-address sources are invalid. Controller automation requires
active default-deny UFW and MUST insert source-scoped allows plus an explicit
catch-all deny ahead of existing rules so broad, ranged, and application-profile
rules cannot expose new LAPI connections. Equivalent rules MUST be rejected
rather than adopted; final order MUST be verified, and rollback MUST remove
only transaction-owned rules. Failed firewall rollback MUST be reported. Plain
HTTP LAPI MUST NOT be exposed to the Internet.

`managed`, `api`, and `webhook` vhosts consume shared ban decisions.
`observe` and `unmanaged` bypass request remediation, while core LNMP
hardening remains active. ACME HTTP-01 paths always bypass remediation.
Default profiles emit bans only; API/webhook sites MUST NOT receive browser
CAPTCHA. Maintained good-actor content is installed for verified crawlers.

Use `lnmp --yes crowdsec repair` after updating project code on an existing
managed installation. It reconciles the managed service sandbox, required
raw-log parser, and project-required Hub collections. Missing Hub content MUST
use the locked rule-update transaction before service repair. Each transaction
preserves root-only copies of the affected service unit, configuration, and
data. Failure or termination MUST restore the affected state and service
health; an unproved restoration MUST be recorded as `rollback-failed`.

Use `lnmp --yes crowdsec rules update` for dynamic Hub content. Manual and
scheduled updates share one non-blocking lock and first refresh only the Hub
index while the engine remains active. An unchanged index MUST avoid a service
stop and backup. A changed index MUST be restored before CrowdSec stops so the
root-only backup covers the complete pre-update configuration and data trees.
The transaction MUST validate required managed content, complete engine
configuration, service health, and LAPI authentication. Failure or termination
restores both trees plus LAPI health; an unproved restoration MUST be recorded
as `rollback-failed`. The Nginx bouncer remains fail-open while LAPI is
unavailable.

`lnmp --yes crowdsec rules schedule enable` explicitly opts a standalone,
controller, or node into the managed daily systemd timer with randomized
per-host delay and persistent catch-up. Existing installations MUST remain
disabled until that command runs. `status` reports timer and root-only update
evidence; `disable` stops future runs without deleting the managed units.
Scheduling updates Hub content only and MUST remain independent of shared LAPI
decisions and pinned engine/bouncer binary upgrades.

Use `lnmp --yes crowdsec allow add <IP-or-CIDR>` on a standalone host or
controller for immediate operator allowlists; nodes consume controller state
and reject local allowlist mutation.

The CrowdSec Central API (Community Blocklist) is opt-in and off by default.
Agents MUST NOT run `lnmp crowdsec capi enable`, or edit `online_client`,
`console.yaml`, or `online_api_credentials.yaml`, unless the operator
explicitly authorized it for that host. `install`, `repair`, and
`rules update` never register or change Central API settings.

```bash
lnmp --yes crowdsec capi enable [--sharing on|off] [--pull-community on|off] \
  [--pull-blocklists on|off] [--direct-origin]   # defaults: off, on, off
lnmp --yes crowdsec capi disable
lnmp crowdsec capi status          # local state, decision counts, allowlist
lnmp crowdsec capi status --remote # authenticates to CAPI; never poll
```

`enable` requires an edge-identity statement and refuses before any side
effect otherwise. With Cloudflare real-IP configured it proceeds only when
`lnmp cloudflare real-ip inspect` passes (else exit `69`) and rejects
`--direct-origin` (exit `64`). Without that configuration it exits `64` unless
`--direct-origin` is given. An agent MUST NOT add `--direct-origin` to satisfy
the gate on its own: it asserts that no proxy fronts the host, which only the
operator can know. Ask, or have the operator run
`lnmp --yes cloudflare real-ip update` first.

`enable` registers an anonymous machine (no account), is valid only on
standalone and controller roles (a node exits `64`), and rewrites all three
switches each run. `--sharing on` exports alert metadata (scenario name/hash,
time, machine ID, source IP, geolocation) to a third party: obtain the
operator's decision and report which switches were set. Before sharing on a
host behind a CDN or proxy, verify real-IP handling. Registration cannot be
undone remotely. Exit `75` means the registration, restart, or authentication
step failed and the transaction was rolled back (or a decision purge must be
rerun); the printed backup holds the pre-change files. Never loop
`capi status --remote`: free accounts are blocked for an hour after repeated
logins.

---

## 10. Human compatibility (unchanged)


Run any command **without** arguments from a real terminal and it prompts
interactively exactly as before. The non-interactive guards only take effect
when there is no TTY or when `--yes`/`NONINTERACTIVE`/`Auto_Install` is set.
There is a single code path for both modes — no separate "agent mode" to keep
in sync.

---

## 11. Release procedure for agents

A formal release is created only by the `Strict release` workflow
(`.github/workflows/release.yml`). Never create the tag or GitHub Release by
hand. An agent MUST proceed in this order and stop at the first failure:

1. Commit each independent change separately after review and container
   verification. Do not mix a feature, a fix, and release metadata in one
   commit.
2. Rename the `Unreleased` heading in `CHANGELOG.md` to
   `## vX.Y.Z — YYYY-MM-DD` (today's date, em dash, format enforced by the
   workflow) and commit it as `chore(release): prepare vX.Y.Z`. The project
   version lives only in the changelog heading and the tag; do not add a
   version file. The next patch number follows the newest existing tag.
3. Locally run `python3 tools/generate-sbom.py --project-version vX.Y.Z
   --project-commit "$(git rev-parse HEAD)" --output <file>` then
   `python3 tools/check-release-security.py <file> --expected-version vX.Y.Z`,
   plus `tests/release_gate_test.sh` and `tests/sbom_test.sh`. Delete the
   generated `tools/__pycache__` and the output afterwards.
4. Push `main`, then block on the push-triggered `CI` and
   `Privileged systemd integration` runs with `gh run watch --exit-status`.
5. Only when both are green, dispatch
   `gh workflow run release.yml --ref main -f version=vX.Y.Z`, confirm the run's
   `headSha` equals the local `HEAD`, and block on it with `gh run watch`.
6. Verify `git rev-list -n1 vX.Y.Z` equals that commit, the release is
   `Latest`, and the published `SBOM.cdx.json` passes
   `tools/check-release-security.py`.

An agent MUST NOT dispatch the release while a prerequisite run is pending or
red, re-run a failed release by editing the tag, or force-push `main`.
