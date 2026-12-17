#!/usr/bin/env python3
"""Generate the deterministic CycloneDX SBOM for pinned LNMP artifacts."""

from __future__ import annotations

import argparse
import json
import subprocess
import shlex
import sys
from pathlib import Path
from urllib.parse import quote

ROOT = Path(__file__).resolve().parents[1]
VERSIONS = ROOT / "versions.conf"
OUTPUT = ROOT / "SBOM.cdx.json"

COMPONENTS = [
    ("nginx", "NGINX", "application", False),
    ("openssl", "OPENSSL", "library", False),
    ("mysql", "MYSQL", "application", True),
    ("mariadb", "MARIADB", "application", False),
    ("php-8.2", "PHP_82", "application", True),
    ("php-8.3", "PHP_83", "application", True),
    ("php-8.4", "PHP_84", "application", False),
    ("php-8.5", "PHP_85", "application", True),
    ("phpredis", "REDIS_EXT", "library", True),
    ("imagick", "IMAGICK", "library", True),
    ("apcu", "APCU", "library", True),
    ("swoole", "SWOOLE", "library", True),
    ("php-memcached", "MEMCACHED_EXT", "library", True),
    ("php-imap", "IMAP_EXT", "library", True),
    ("redis", "REDIS", "application", True),
    ("memcached", "MEMCACHED", "application", True),
    ("crowdsec", "CROWDSEC", "application", True),
    ("crowdsec-nginx-bouncer", "CROWDSEC_NGINX_BOUNCER", "library", True),
    ("jemalloc", "JEMALLOC", "library", True),
    ("luajit2", "LUAJIT", "library", True),
    ("lua-nginx-module", "LUA_NGINX_MODULE", "library", True),
    ("lua-resty-core", "LUA_RESTY_CORE", "library", True),
    ("lua-resty-lrucache", "LUA_RESTY_LRUCACHE", "library", True),
    ("ngx-devel-kit", "NGX_DEVEL_KIT", "library", True),
    ("composer", "COMPOSER", "application", True),
    ("wp-cli", "WP_CLI", "application", True),
    ("docker-install", "DOCKER_INSTALL", "application", True),
    ("acme.sh", "ACME_SH", "application", True),
]

REDIS_SECURITY_ADVISORY_URL = (
    "https://redis.io/blog/"
    "security-advisory-cve202623479-cve202625243-cve-2026-25588-"
    "cve202625589-cve-2026-23631"
)
REDIS_ADVISORIES = [
    (
        "CVE-2026-25243",
        "high",
        "Redis OSS/CE fixed this issue in 8.6.3 and later release lines; "
        "the pinned Redis 8.12.2 release is not affected.",
    ),
    (
        "CVE-2026-23631",
        "medium",
        "Redis OSS/CE fixed this issue in 8.6.3 and later release lines; "
        "the pinned Redis 8.12.2 release is not affected.",
    ),
    (
        "CVE-2026-23479",
        "high",
        "Redis OSS/CE fixed this issue in 8.6.3 and later release lines; "
        "the pinned Redis 8.12.2 release is not affected.",
    ),
]

FIXED_ADVISORY_GROUPS = [
    {
        "components": ("nginx",),
        "source": {
            "name": "Nginx Security Advisories",
            "url": "https://nginx.org/en/security_advisories.html",
        },
        "detail": (
            "The pinned Nginx 1.30.9 stable release is outside the affected "
            "range and contains the upstream fix."
        ),
        "recommendation": "Remain on Nginx 1.30.9 or a later security release.",
        "advisories": (
            ("CVE-2026-137663", "medium"),
            ("CVE-2026-141128", "medium"),
            ("CVE-2026-141132", "medium"),
            ("CVE-2026-141133", "medium"),
            ("CVE-2026-141135", "medium"),
            ("CVE-2026-141138", "medium"),
        ),
    },
    {
        "components": ("php-8.2", "php-8.3", "php-8.4", "php-8.5"),
        "source": {
            "name": "PHP 8 ChangeLog",
            "url": "https://www.php.net/ChangeLog-8.php#8.4.29",
        },
        "detail": (
            "Every pinned PHP release series is at its 17 December 2026 "
            "security release and contains the upstream fix."
        ),
        "recommendation": "Remain on the pinned PHP targets or later security releases.",
        "advisories": (
            ("CVE-2026-151113", "critical"),
            ("CVE-2026-150630", "critical"),
            ("CVE-2024-8928", "high"),
            ("CVE-2026-150739", "high"),
            ("CVE-2026-150387", "medium"),
            ("CVE-2026-151070", "critical"),
            ("CVE-2026-151083", "medium"),
            ("CVE-2026-151112", "medium"),
            ("CVE-2026-150728", "medium"),
            ("CVE-2026-151055", "medium"),
            ("CVE-2026-151056", "medium"),
            ("CVE-2026-128988", "critical"),
            ("CVE-2026-150185", "high"),
            ("CVE-2026-150690", "medium"),
            ("CVE-2026-150691", "critical"),
        ),
    },
    {
        "components": ("composer",),
        "source": {
            "name": "Composer Security Advisory",
            "url": (
                "https://github.com/composer/composer/security/advisories/"
                "GHSA-9hpw-685q-356f"
            ),
        },
        "detail": (
            "The pinned Composer 2.11.4 release contains the upstream fix for "
            "untrusted-project code execution."
        ),
        "recommendation": "Remain on Composer 2.11.4 or a later security release.",
        "advisories": (("GHSA-9hpw-685q-356f", "high"),),
    },
]


def load_values() -> dict[str, str]:
    names = {"SECURITY_BASELINE_DATE", "OPENSSL_SECURITY_PATCHSET"}
    for _, prefix, _, _ in COMPONENTS:
        names.update((f"{prefix}_VER", f"{prefix}_URL", f"{prefix}_SHA256"))
    names.add("DOCKER_INSTALL_COMMIT")
    script = [f"source {shlex.quote(str(VERSIONS))}"]
    for name in sorted(names):
        script.append(f"printf '%s\\0%s\\0' {name!r} \"${{{name}:-}}\"")
    script.append(
        "printf '%s\\0%s\\0' OPENSSL_PATCH_COUNT \"${#OPENSSL_PATCH_URLS[@]}\""
    )
    script.append(
        "for i in \"${!OPENSSL_PATCH_URLS[@]}\"; do "
        "printf 'OPENSSL_PATCH_URL_%s\\0%s\\0OPENSSL_PATCH_SHA256_%s\\0%s\\0' "
        "\"$i\" \"${OPENSSL_PATCH_URLS[$i]}\" \"$i\" \"${OPENSSL_PATCH_SHA256S[$i]}\"; "
        "done"
    )
    raw = subprocess.run(
        ["bash", "-c", ";".join(script)],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout.split(b"\0")
    values = {}
    for index in range(0, len(raw) - 1, 2):
        values[raw[index].decode()] = raw[index + 1].decode()
    return values


def build_bom(
    values: dict[str, str],
    project_version: str = "unreleased",
    project_commit: str = "",
) -> dict[str, object]:
    components = []
    for name, prefix, component_type, optional in COMPONENTS:
        version_key = f"{prefix}_VER"
        if prefix == "DOCKER_INSTALL":
            version_key = "DOCKER_INSTALL_COMMIT"
        version = values[version_key]
        url = values[f"{prefix}_URL"]
        digest = values[f"{prefix}_SHA256"]
        ref = f"pkg:generic/{quote(name, safe='')}@{quote(version, safe='')}"
        components.append(
            {
                "type": component_type,
                "bom-ref": ref,
                "name": name,
                "version": version,
                "scope": "optional" if optional else "required",
                "hashes": [{"alg": "SHA-256", "content": digest}],
                "purl": ref,
                "externalReferences": [{"type": "distribution", "url": url}],
                "properties": [
                    {"name": "lnmp:install-optional", "value": str(optional).lower()}
                ],
            }
        )
    for index in range(int(values["OPENSSL_PATCH_COUNT"])):
        url = values[f"OPENSSL_PATCH_URL_{index}"]
        digest = values[f"OPENSSL_PATCH_SHA256_{index}"]
        patchset = values["OPENSSL_SECURITY_PATCHSET"] or values["OPENSSL_VER"]
        version = f"{patchset}-patch-{index + 1}"
        ref = f"pkg:generic/openssl-security-patch@{quote(version, safe='')}"
        components.append(
            {
                "type": "file",
                "bom-ref": ref,
                "name": "openssl-security-patch",
                "version": version,
                "scope": "required",
                "hashes": [{"alg": "SHA-256", "content": digest}],
                "purl": ref,
                "externalReferences": [{"type": "distribution", "url": url}],
                "properties": [
                    {"name": "lnmp:openssl-patch-order", "value": str(index + 1)}
                ],
            }
        )
    refs_by_name = {item["name"]: item["bom-ref"] for item in components}
    redis_ref = refs_by_name["redis"]
    vulnerabilities = []
    for cve, severity, detail in REDIS_ADVISORIES:
        vulnerabilities.append(
            {
                "id": cve,
                "source": {
                    "name": "Redis Security Advisory",
                    "url": REDIS_SECURITY_ADVISORY_URL,
                },
                "ratings": [{"severity": severity, "method": "other"}],
                "analysis": {
                    "state": "not_affected",
                    "detail": detail,
                },
                "affects": [{"ref": redis_ref}],
                "recommendation": "Remain on Redis 8.12.2 or a later security release.",
            }
        )
    for group in FIXED_ADVISORY_GROUPS:
        affected_refs = [{"ref": refs_by_name[name]} for name in group["components"]]
        for identifier, severity in group["advisories"]:
            vulnerabilities.append(
                {
                    "id": identifier,
                    "source": group["source"],
                    "ratings": [{"severity": severity, "method": "other"}],
                    "analysis": {
                        "state": "resolved_with_pedigree",
                        "detail": group["detail"],
                    },
                    "affects": affected_refs,
                    "recommendation": group["recommendation"],
                }
            )
    baseline = values["SECURITY_BASELINE_DATE"]
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.6",
        "version": 1,
        "metadata": {
            "timestamp": f"{baseline}T00:00:00Z",
            "component": {
                "type": "application",
                "bom-ref": f"pkg:github/nczz/lnmp-stack@{quote(project_version, safe='')}",
                "name": "lnmp-stack",
                "version": project_version,
                "purl": f"pkg:github/nczz/lnmp-stack@{quote(project_version, safe='')}",
            },
            "properties": [
                {"name": "lnmp:security-baseline-date", "value": baseline},
                {
                    "name": "lnmp:release-state",
                    "value": "unreleased" if project_version == "unreleased" else "release",
                },
                {
                    "name": "lnmp:scope",
                    "value": "Direct pinned source and binary artifacts; host distribution packages are inventoried by the deployed OS.",
                },
            ]
            + (
                [{"name": "lnmp:source-commit", "value": project_commit}]
                if project_commit
                else []
            ),
        },
        "components": components,
        "vulnerabilities": vulnerabilities,
    }


def render(project_version: str = "unreleased", project_commit: str = "") -> bytes:
    bom = build_bom(load_values(), project_version, project_commit)
    return (json.dumps(bom, indent=2, sort_keys=True) + "\n").encode()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="fail when output is stale")
    parser.add_argument("--output", type=Path, default=OUTPUT)
    parser.add_argument("--project-version", default="unreleased")
    parser.add_argument("--project-commit", default="")
    args = parser.parse_args()
    content = render(args.project_version, args.project_commit)
    if args.check:
        if not args.output.exists() or args.output.read_bytes() != content:
            print(f"{args.output} is stale; run tools/generate-sbom.py", file=sys.stderr)
            return 1
        return 0
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(content)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
