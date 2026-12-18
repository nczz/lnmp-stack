#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

mapfile -t version_pins < <(
    bash -c '
        source "$1"
        for name in $(compgen -A variable); do
            [[ "$name" = *_VER ]] || continue
            printf "%s=%s\n" "$name" "${!name}"
        done
    ' _ "${REPO_DIR}/versions.conf"
)
for pin in "${version_pins[@]}"; do
    name=${pin%%=*}
    value=${pin#*=}
    lower=${value,,}
    [[ ! "$lower" =~ (alpha|beta|preview|snapshot|nightly|dev|rc([0-9._-]|$)) ]] \
        || fail "${name} is not a stable release: ${value}"
done

mapfile -t artifact_urls < <(
    bash -c '
        source "$1"
        for name in $(compgen -A variable); do
            [[ "$name" = *_URL ]] || continue
            printf "%s=%s\n" "$name" "${!name}"
        done
    ' _ "${REPO_DIR}/versions.conf"
)
for pin in "${artifact_urls[@]}"; do
    name=${pin%%=*}
    value=${pin#*=}
    lower=${value,,}
    case "$lower" in
        */master/*|*/main/*|*/latest/*|*/nightly/*)
            fail "${name} uses a moving artifact URL: ${value}"
            ;;
    esac
done

cat > "${TEST_TMP}/safe.json" <<'EOF'
{
  "metadata": {"component": {"version": "v9.9.9"}},
  "vulnerabilities": [{
    "id": "CVE-TEST",
    "source": {"url": "https://example.invalid/advisory"},
    "analysis": {
      "state": "not_affected",
      "detail": "The pinned release is outside the affected version range."
    }
  }]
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
cat > "${TEST_TMP}/unsupported-claim.json" <<'EOF'
{
  "metadata": {"component": {"version": "v9.9.9"}},
  "vulnerabilities": [{
    "id": "CVE-UNSUPPORTED",
    "analysis": {
      "state": "not_affected",
      "detail": "Claim without a source."
    }
  }]
}
EOF
if python3 "${REPO_DIR}/tools/check-release-security.py" \
    "${TEST_TMP}/unsupported-claim.json" --expected-version v9.9.9 >/dev/null 2>&1; then
    fail 'release gate accepted an unsupported not_affected claim'
fi
if python3 "${REPO_DIR}/tools/check-release-security.py" \
    "${TEST_TMP}/safe.json" --expected-version v9.9.8 >/dev/null 2>&1; then
    fail 'release gate accepted a mismatched SBOM version'
fi

printf 'release_gate_test: PASS\n'
