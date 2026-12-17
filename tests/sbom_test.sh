#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

python3 "${REPO_DIR}/tools/generate-sbom.py" --check
python3 - "${REPO_DIR}/SBOM.cdx.json" "${REPO_DIR}/tools/generate-sbom.py" <<'PY'
import importlib.util
import json
import sys

with open(sys.argv[1], encoding='utf-8') as stream:
    bom = json.load(stream)
spec = importlib.util.spec_from_file_location('generate_sbom', sys.argv[2])
generator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(generator)
assert bom['bomFormat'] == 'CycloneDX'
assert bom['specVersion'] == '1.6'
assert bom['metadata']['component']['version'] == 'unreleased'
assert {'name': 'lnmp:release-state', 'value': 'unreleased'} in bom['metadata']['properties']
refs = {component['bom-ref'] for component in bom['components']}
assert len(refs) == len(bom['components'])
for component in bom['components']:
    assert len(component['hashes']) == 1
    assert component['hashes'][0]['alg'] == 'SHA-256'
    assert len(component['hashes'][0]['content']) == 64
    assert component['externalReferences'][0]['url'].startswith('https://')
refs_by_name = {
    component["name"]: component["bom-ref"] for component in bom["components"]
}
by_id = {item["id"]: item for item in bom["vulnerabilities"]}
redis_ids = {
    "CVE-2026-25243",
    "CVE-2026-23631",
    "CVE-2026-23479",
}
fixed_ids = {
    identifier
    for group in generator.FIXED_ADVISORY_GROUPS
    for identifier, _ in group["advisories"]
}
assert set(by_id) == redis_ids | fixed_ids, by_id
for identifier in redis_ids:
    item = by_id[identifier]
    assert item["affects"] == [{"ref": refs_by_name["redis"]}]
    assert item["analysis"]["state"] == "not_affected"
    assert "8.6.3" in item["analysis"]["detail"]
    assert "8.12.2" in item["analysis"]["detail"]
    assert item["source"] == {
        "name": "Redis Security Advisory",
        "url": generator.REDIS_SECURITY_ADVISORY_URL,
    }
for group in generator.FIXED_ADVISORY_GROUPS:
    expected_refs = [{"ref": refs_by_name[name]} for name in group["components"]]
    for identifier, severity in group["advisories"]:
        item = by_id[identifier]
        assert item["affects"] == expected_refs
        assert item["ratings"] == [{"severity": severity, "method": "other"}]
        assert item["analysis"]["state"] == "resolved_with_pedigree"
        assert item["analysis"]["detail"] == group["detail"]
        assert item["source"] == group["source"]
values = generator.load_values()
values.update({
    'OPENSSL_PATCH_COUNT': '1',
    'OPENSSL_SECURITY_PATCHSET': 'test-fix',
    'OPENSSL_PATCH_URL_0': 'https://example.invalid/openssl.patch',
    'OPENSSL_PATCH_SHA256_0': 'a' * 64,
})
patched = generator.build_bom(values)
patch = next(item for item in patched['components'] if item['name'] == 'openssl-security-patch')
assert patch['version'] == 'test-fix-patch-1'
assert patch['hashes'] == [{'alg': 'SHA-256', 'content': 'a' * 64}]
PY

printf 'sbom_test: PASS\n'
