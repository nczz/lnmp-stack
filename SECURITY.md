# Security Policy

## Supported release line

Only the latest compatible stable release receives security fixes. Prerelease, preview, experimental, moving-branch, and unclear release artifacts are not eligible for publication. Release-series changes for Nginx, PHP, MariaDB/MySQL, or Redis, plus WP-CLI major-version changes, remain explicit `REVIEW` operations; patch updates never cross those boundaries automatically.

## Dependency evidence and release gate

`versions.conf` is the immutable artifact source of truth. `SBOM.cdx.json` is a deterministic CycloneDX 1.6 inventory of every direct pinned source or binary artifact and its SHA-256 digest. Regenerate it with `tools/generate-sbom.py`; CI rejects stale output with `tests/sbom_test.sh`. Distribution packages installed on a host are outside this source SBOM and must be inventoried with that host's package manager or deployment scanner.

A release is blocked when any supported, reachable component has an unresolved known vulnerability without a documented non-exposure proof or complete mitigation. “Latest” does not mean “CVE-free,” and the project does not make an unqualified no-CVE claim. Primary upstream advisories, release notes, lifecycle state, artifact checksums, behavior tests, and privileged upgrade/fresh-install tests are reviewed before a tag is published.

The only supported publication path is `.github/workflows/release.yml`,
dispatched from `main`. It requires warning-clean static checks, behavior tests
across every supported Ubuntu release, a release-identified SBOM,
`tools/check-release-security.py`, and the privileged fresh-install and
released-version upgrade matrix before it can create a tag or GitHub release.
Existing tags are rejected rather than reused. The integration workflow also
runs on every relevant push to `main`. Direct manual tags or releases bypass
these controls and are unsupported.

The Redis advisory assessment is version-scoped: Redis' official security matrix records CVE-2026-25243, CVE-2026-23631, and CVE-2026-23479 as fixed in OSS/CE 8.6.3 and corresponding later release lines. The pinned Redis 8.12.2 security release is recorded as `not_affected` with that upstream HTTPS evidence. The release gate rejects unresolved findings and `not_affected`, `false_positive`, or `resolved_with_pedigree` findings that lack explanatory detail and an HTTPS source; it does not claim that any component is permanently CVE-free.

The 2026-12-18 baseline records the Nginx 1.30.9, PHP 8.2.37 / 8.3.38 /
8.4.29 / 8.5.14, and Composer 2.11.4 security fixes with upstream evidence in
the generated SBOM. Memcached 1.6.47 and acme.sh 3.1.8 are pinned to their
security-hardened upstream releases. These findings remain version-scoped;
future advisories require a new review and release.

The operator-tool assessment is intentionally fail-closed. acme.sh 3.1.8 is the
latest immutable upstream tag; an observed 3.1.9 client is an untagged moving
snapshot and is preserved as `AHEAD`, not adopted as a release or downgraded.
Managed clients have upstream auto-upgrade disabled so only verified repository
artifacts change the executable. WP-CLI 2.12.0 is the pinned stable compatible
release. WP-CLI 3.0.1 is excluded from fresh installation and upgrades while
upstream issue [wp-cli/wp-cli#6520](https://github.com/wp-cli/wp-cli/issues/6520)
remains unresolved: its autoloader regression is reproducible for sites that
load older WP-CLI or Mustache dependencies. A later stable target requires both
an upstream fix and complete candidate workload evidence.

## Reporting a vulnerability

Do not open a public issue for an undisclosed vulnerability. Use GitHub's private vulnerability reporting for `nczz/lnmp-stack` and include affected versions, prerequisites, reproduction steps, and impact. Do not include production credentials or customer data.
