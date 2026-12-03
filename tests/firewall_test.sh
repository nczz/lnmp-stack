#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT
FAKE_BIN="${TEST_TMP}/bin"
mkdir -p "$FAKE_BIN"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

cat > "${FAKE_BIN}/netfilter" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
name="${0##*/}"
family=v4
[[ "$name" = ip6tables ]] && family=v6
state="${FIREWALL_TEST_STATE}.${family}"
command_name="${1:-}"
shift || true
case "$command_name" in
    -S)
        cat "$state"
        ;;
    -C)
        rule="-A $*"
        grep -Fx -- "$rule" "$state" >/dev/null
        ;;
    -A)
        printf '%s\n' "-A $*" >> "$state"
        ;;
    -I)
        chain="$1"
        shift
        if [[ "${1:-}" =~ ^[0-9]+$ ]]; then shift; fi
        rule="-A ${chain} $*"
        tmp="${state}.tmp"
        {
            head -n 1 "$state"
            printf '%s\n' "$rule"
            tail -n +2 "$state"
        } > "$tmp"
        mv "$tmp" "$state"
        ;;
    -D)
        rule="-A $*"
        grep -Fx -- "$rule" "$state" >/dev/null || exit 1
        tmp="${state}.tmp"
        awk -v rule="$rule" '!removed && $0 == rule { removed=1; next } { print }' "$state" > "$tmp"
        mv "$tmp" "$state"
        ;;
    *)
        printf 'Unsupported fake %s command: %s %s\n' "$name" "$command_name" "$*" >&2
        exit 98
        ;;
esac
EOF
chmod +x "${FAKE_BIN}/netfilter"
ln -s netfilter "${FAKE_BIN}/iptables"
ln -s netfilter "${FAKE_BIN}/ip6tables"

cat > "${FAKE_BIN}/ufw" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" = status ]] && { printf 'Status: inactive\n'; exit 0; }
exit 98
EOF
cat > "${FAKE_BIN}/netfilter-persistent" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" = save ]] || exit 98
printf 'save\n' >> "${FIREWALL_TEST_STATE}.saves"
EOF
chmod +x "${FAKE_BIN}/ufw" "${FAKE_BIN}/netfilter-persistent"

export FIREWALL_TEST_STATE="${TEST_TMP}/rules"
export PATH="${FAKE_BIN}:${PATH}"
printf '%s\n' '-P INPUT ACCEPT' '-A INPUT -p tcp -m u32 --u32 0=0 -j DROP' > "${FIREWALL_TEST_STATE}.v4"
printf '%s\n' '-P INPUT ACCEPT' > "${FIREWALL_TEST_STATE}.v6"

bash "${REPO_DIR}/tools/firewall.sh" deny 3306 tcp >/dev/null
[[ "$(grep -Fc -- '-A INPUT -p tcp --dport 3306 -j DROP' "${FIREWALL_TEST_STATE}.v4")" = 1 ]] \
    || fail 'IPv4 deny was not added under an ACCEPT policy'
[[ "$(grep -Fc -- '-A INPUT -p tcp --dport 3306 -j DROP' "${FIREWALL_TEST_STATE}.v6")" = 1 ]] \
    || fail 'IPv6 deny was not added under an ACCEPT policy'

iptables -C INPUT -p tcp --dport 3306 -j DROP \
    || fail 'fake IPv4 firewall cannot observe the first deny'
ip6tables -C INPUT -p tcp --dport 3306 -j DROP \
    || fail 'fake IPv6 firewall cannot observe the first deny'
bash "${REPO_DIR}/tools/firewall.sh" deny 3306 tcp >/dev/null
[[ "$(grep -Fc -- '-A INPUT -p tcp --dport 3306 -j DROP' "${FIREWALL_TEST_STATE}.v4")" = 1 ]] \
    || fail 'repeated deny duplicated the IPv4 rule'

bash "${REPO_DIR}/tools/firewall.sh" allow 3306 tcp >/dev/null
! grep -F -- '-A INPUT -p tcp --dport 3306 -j DROP' "${FIREWALL_TEST_STATE}.v4" >/dev/null \
    || fail 'allow left the IPv4 deny in place'
grep -F -- '-A INPUT -p tcp --dport 3306 -j ACCEPT' "${FIREWALL_TEST_STATE}.v4" >/dev/null \
    || fail 'allow did not add the IPv4 accept rule'
grep -F -- '-A INPUT -p tcp --dport 3306 -j ACCEPT' "${FIREWALL_TEST_STATE}.v6" >/dev/null \
    || fail 'allow did not add the IPv6 accept rule'

printf '%s\n' '-P INPUT DROP' '-A INPUT -p tcp --dport 3306 -j ACCEPT' > "${FIREWALL_TEST_STATE}.v4"
printf '%s\n' '-P INPUT DROP' '-A INPUT -p tcp --dport 3306 -j ACCEPT' > "${FIREWALL_TEST_STATE}.v6"
bash "${REPO_DIR}/tools/firewall.sh" deny 3306 tcp >/dev/null
! grep -F -- '--dport 3306' "${FIREWALL_TEST_STATE}.v4" >/dev/null \
    || fail 'deny under a DROP policy left a redundant port rule'
! grep -F -- '--dport 3306' "${FIREWALL_TEST_STATE}.v6" >/dev/null \
    || fail 'IPv6 deny under a DROP policy left a redundant port rule'
[[ -s "${FIREWALL_TEST_STATE}.saves" ]] || fail 'firewall changes were not persisted'

printf 'firewall_test: PASS\n'
