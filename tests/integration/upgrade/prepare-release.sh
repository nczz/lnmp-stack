#!/usr/bin/env bash
set -euo pipefail
umask 022

readonly RELEASE_COMMIT=350f82dc8abbf6d6e1374e289d52ad6ac5a1ae83
readonly RELEASE_REPOSITORY=https://github.com/nczz/lnmp-stack.git
readonly RELEASE_ROOT=/opt/lnmp-stack

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

[[ $(id -u) -eq 0 ]] || fail 'released-version fixture must run as root'
[[ $(ps -p 1 -o comm=) == systemd ]] || fail 'PID 1 is not systemd'
[[ ! -e "$RELEASE_ROOT" ]] || fail "release root already exists: $RELEASE_ROOT"

git init --quiet "$RELEASE_ROOT"
git -C "$RELEASE_ROOT" remote add origin "$RELEASE_REPOSITORY"
git -C "$RELEASE_ROOT" fetch --quiet --depth=1 origin "$RELEASE_COMMIT"
[[ "$(git -C "$RELEASE_ROOT" rev-parse FETCH_HEAD)" == "$RELEASE_COMMIT" ]] \
    || fail 'fetched release commit does not match the immutable fixture'
git -C "$RELEASE_ROOT" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD
rm -rf "${RELEASE_ROOT}/.git"
cat > "${RELEASE_ROOT}/lnmp.conf.local" <<'EOF'
Auto_Install='y'
Enable_Nginx_Openssl='n'
Enable_Nginx_HTTP3='n'
Enable_Nginx_Xslt='n'
Memory_Allocator='system'
EOF
chmod 0600 "${RELEASE_ROOT}/lnmp.conf.local"
# v1.7.38 predates the installer's container-aware sysctl and journald
# handling. Docker cannot expose every host-level key, and restarting journald
# reports failure despite restoring the daemon. Mask only those two known
# fixture setup calls; all other probes and systemd operations remain real.
cat > /usr/local/sbin/sysctl <<'EOF'
#!/usr/bin/env bash
if [[ $# -eq 2 && "$1" == -p && "$2" == /etc/sysctl.d/99-lnmp.conf ]] \
    && systemd-detect-virt --container >/dev/null 2>&1; then
    /usr/sbin/sysctl "$@" || true
    exit 0
fi
exec /usr/sbin/sysctl "$@"
EOF
cat > /usr/local/bin/systemctl <<'EOF'
#!/usr/bin/env bash
if [[ $# -eq 2 && "$1" == restart && "$2" == systemd-journald ]] \
    && systemd-detect-virt --container >/dev/null 2>&1; then
    /usr/bin/systemctl "$@" || true
    exit 0
fi
exec /usr/bin/systemctl "$@"
EOF
chmod 0755 /usr/local/sbin/sysctl /usr/local/bin/systemctl

cd "$RELEASE_ROOT"
if ! ./install.sh --auto nginx; then
    rm -f /usr/local/sbin/sysctl /usr/local/bin/systemctl
    fail 'released-version fixture installation failed'
fi
rm -f /usr/local/sbin/sysctl /usr/local/bin/systemctl
systemctl is-enabled nginx >/dev/null
systemctl is-active --quiet nginx
# Model an operator opting into the candidate's Lua runtime after the released
# non-Lua service is healthy. The upgrade must add it without replacing the
# operator-owned configuration or interrupting active traffic.
printf '%s\n' "Enable_Nginx_Lua='y'" >> "${RELEASE_ROOT}/lnmp.conf.local"

install -d -o www -g www -m 0750 /home/wwwroot/upgrade.e2e.test
printf '%s\n' 'released-version-response' > /home/wwwroot/upgrade.e2e.test/index.html
python3 - <<'PY'
from pathlib import Path
path = Path('/home/wwwroot/upgrade.e2e.test/slow.bin')
chunk = bytes(range(256)) * 4096
with path.open('wb') as stream:
    for _ in range(7):
        stream.write(chunk)
PY
chown -R www:www /home/wwwroot/upgrade.e2e.test
ln -s index.html /home/wwwroot/upgrade.e2e.test/current

install -d -m 0700 /usr/local/nginx/conf/ssl/upgrade.e2e.test
openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
    -subj '/CN=upgrade.e2e.test' \
    -keyout /usr/local/nginx/conf/ssl/upgrade.e2e.test/key.pem \
    -out /usr/local/nginx/conf/ssl/upgrade.e2e.test/fullchain.pem \
    >/dev/null 2>&1
chmod 0600 /usr/local/nginx/conf/ssl/upgrade.e2e.test/key.pem
chmod 0644 /usr/local/nginx/conf/ssl/upgrade.e2e.test/fullchain.pem

cat > /usr/local/nginx/conf/vhost/upgrade.e2e.test.conf <<'EOF'
server {
    listen 80;
    listen 8443 ssl;
    server_name upgrade.e2e.test;
    root /home/wwwroot/upgrade.e2e.test;
    index index.html;
    ssl_certificate ssl/upgrade.e2e.test/fullchain.pem;
    ssl_certificate_key ssl/upgrade.e2e.test/key.pem;
}
EOF
install -d -m 0755 /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/10-upgrade-e2e.conf <<'EOF'
[Service]
Environment=LNMP_UPGRADE_E2E=1
EOF
systemctl daemon-reload
/usr/local/nginx/sbin/nginx -t
systemctl reload nginx
for _ in $(seq 1 30); do
    if curl --fail --silent --show-error --max-time 2 \
        -H 'Host: upgrade.e2e.test' http://127.0.0.1/ \
        | grep -Fqx 'released-version-response'; then
        exit 0
    fi
    sleep 1
done
fail 'released Nginx fixture did not become ready'
