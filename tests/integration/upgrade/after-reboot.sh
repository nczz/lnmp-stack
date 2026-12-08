#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

snapshot_path() {
    local path=$1 metadata digest
    metadata=$(stat -c '%a:%u:%g:%F' "$path")
    if [[ -L "$path" ]]; then
        digest="link:$(readlink "$path")"
    elif [[ -f "$path" ]]; then
        digest=$(sha256sum "$path" | cut -d' ' -f1)
    else
        digest='directory'
    fi
    printf '%s\t%s\t%s\n' "$path" "$metadata" "$digest"
}

[[ $(cat /var/lib/lnmp/upgrade-e2e-complete) == success ]] \
    || fail 'successful upgrade marker is absent after systemd restart'
systemctl is-active --quiet nginx
unexpected_failed=$(systemctl --failed --no-legend --plain \
    | awk '{print $1}' \
    | grep -Ev '^(systemd-journal-flush\.service|systemd-journald\.service|systemd-logind\.service|systemd-journald-dev-log\.socket|systemd-journald\.socket)$' \
    || true)
[[ -z "$unexpected_failed" ]] \
    || fail "systemd has unexpected failed units after restart: ${unexpected_failed//$'\n'/,}"
/usr/local/nginx/sbin/nginx -t
curl --fail --silent --show-error --max-time 3 \
    -H 'Host: upgrade.e2e.test' http://127.0.0.1/ \
    | grep -Fqx 'released-version-response' \
    || fail 'upgraded vhost is unavailable after systemd restart'
expected_slow=$(cat /var/lib/lnmp/upgrade-e2e-slow.sha256)
[[ "$(sha256sum /home/wwwroot/upgrade.e2e.test/slow.bin | cut -d' ' -f1)" == "$expected_slow" ]] \
    || fail 'webroot payload changed after systemd restart'
while IFS=$'\t' read -r path metadata digest; do
    expected="${path}"$'\t'"${metadata}"$'\t'"${digest}"
    [[ "$(snapshot_path "$path")" == "$expected" ]] \
        || fail "operator-owned path changed after systemd restart: ${path}"
done < /var/lib/lnmp/upgrade-e2e-preservation.manifest
printf 'PASS: upgraded runtime and operator state survived systemd restart\n'
