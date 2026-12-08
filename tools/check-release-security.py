#!/usr/bin/env python3
"""Fail a release when its CycloneDX SBOM has unresolved findings."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

PASSING_STATES = {"resolved", "resolved_with_pedigree", "false_positive", "not_affected"}
EVIDENCE_STATES = {"resolved_with_pedigree", "false_positive", "not_affected"}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("sbom", type=Path)
    parser.add_argument("--expected-version", required=True)
    args = parser.parse_args()

    with args.sbom.open(encoding="utf-8") as stream:
        bom = json.load(stream)

    actual_version = bom.get("metadata", {}).get("component", {}).get("version")
    failures = []
    if actual_version != args.expected_version:
        failures.append(
            f"SBOM project version {actual_version!r} does not match {args.expected_version!r}"
        )

    for vulnerability in bom.get("vulnerabilities", []):
        state = vulnerability.get("analysis", {}).get("state", "unresolved")
        identifier = vulnerability.get("id", "unknown")
        if state not in PASSING_STATES:
            failures.append(f"{identifier}: {state}")
            continue
        if state in EVIDENCE_STATES:
            detail = vulnerability.get("analysis", {}).get("detail", "").strip()
            source_url = vulnerability.get("source", {}).get("url", "")
            if not detail or not source_url.startswith("https://"):
                failures.append(f"{identifier}: {state} lacks HTTPS source evidence")

    if failures:
        print("Release blocked by SBOM policy:", file=sys.stderr)
        for failure in failures:
            print(f"- {failure}", file=sys.stderr)
        return 1
    print(f"Release security gate passed for {args.expected_version}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
