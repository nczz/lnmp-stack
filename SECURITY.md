# Security Policy

## Supported release line

Only the latest published release receives security fixes. Release-series changes for Nginx, PHP, MariaDB/MySQL, or Redis, plus WP-CLI major-version changes, remain explicit `REVIEW` operations; patch updates never cross those boundaries automatically.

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

As of the baseline date recorded in `versions.conf`, Redis has three upstream advisories without a fixed release: CVE-2026-25243, CVE-2026-23631, and CVE-2026-23479. They are represented as exploitable findings in the SBOM, so the strict release workflow fails before privileged tests or publication. Redis is optional and loopback-bound by default, but that reduces exposure rather than fixing the defects. The next release remains blocked until upstream publishes a fixed artifact that can be pinned and verified, or the affected component is removed through an explicitly reviewed compatibility change.

## Reporting a vulnerability

Do not open a public issue for an undisclosed vulnerability. Use GitHub's private vulnerability reporting for `nczz/lnmp-stack` and include affected versions, prerequisites, reproduction steps, and impact. Do not include production credentials or customer data.
