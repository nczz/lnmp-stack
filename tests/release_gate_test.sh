#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

cat > "${TEST_TMP}/safe.json" <<'EOF'
{
  "metadata": {"component": {"version": "v9.9.9"}},
  "vulnerabilities": [
    {"id": "CVE-TEST", "analysis": {"state": "not_affected"}}
  ]
}
EOF
python3 "${REPO_DIR}/tools/check-release-security.py" \
    "${TEST_TMP}/safe.json" --expected-version v9.9.9 >/dev/null

cat > "${TEST_TMP}/blocked.json" <<'EOF'
{
  "metadata": {"component": {"version": "v9.9.9"}},
  "vulnerabilities": [
    {"id": "CVE-TEST", "analysis": {"state": "exploitable"}}
  ]
}
EOF
if python3 "${REPO_DIR}/tools/check-release-security.py" \
    "${TEST_TMP}/blocked.json" --expected-version v9.9.9 >/dev/null 2>&1; then
    fail 'release gate accepted an exploitable vulnerability'
fi
if python3 "${REPO_DIR}/tools/check-release-security.py" \
    "${TEST_TMP}/safe.json" --expected-version v9.9.8 >/dev/null 2>&1; then
    fail 'release gate accepted a mismatched SBOM version'
fi

printf 'release_gate_test: PASS\n'
