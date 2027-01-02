#!/usr/bin/env bash
set -euo pipefail
umask 022

REPO_DIR=/opt/lnmp-stack
NGINX=/usr/local/nginx/sbin/nginx
CSCLI=/usr/local/bin/cscli
CROWDSEC=/usr/local/bin/crowdsec

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_file() {
    [[ -f "$1" && ! -L "$1" ]] || fail "$2"
}

assert_contains() {
    grep -Fq -- "$2" "$1" || fail "$3"
}

http_code() {
    local source=$1 host=$2 path=${3:-/} method=${4:-GET}
    local -a method_args=(--request "$method")
    [[ "$method" != HEAD ]] || method_args=(--head)
    curl --interface "$source" --max-time 3 --silent --output /dev/null \
        "${method_args[@]}" --write-out '%{http_code}' \
        -H "Host: $host" "http://127.0.0.1${path}" || true
}

wait_http_code() {
    local expected=$1 source=$2 host=$3 path=${4:-/} method=${5:-GET} code=''
    for _ in $(seq 1 45); do
        code=$(http_code "$source" "$host" "$path" "$method")
        [[ "$code" == "$expected" ]] && return 0
        sleep 1
    done
    fail "$method $host${path} from $source returned ${code:-none}, expected $expected"
}

wait_http_redirect() {
    local expected=$1 source=$2 host=$3 path=$4 actual=''
    for _ in $(seq 1 45); do
        actual=$(curl --interface "$source" --max-time 3 --silent \
            --output /dev/null --write-out '%{redirect_url}' \
            -H "Host: $host" "http://127.0.0.1${path}" || true)
        [[ "$actual" == "$expected" ]] && return 0
        sleep 1
    done
    fail "$host$path redirected to ${actual:-missing}, expected $expected"
}

wait_https_redirect() {
    local expected=$1 host=$2 path=$3 actual=''
    for _ in $(seq 1 45); do
        actual=$(curl --noproxy '*' --max-time 3 --silent --insecure \
            --output /dev/null --write-out '%{redirect_url}' \
            --resolve "${host}:443:127.0.0.1" "https://${host}${path}" || true)
        [[ "$actual" == "$expected" ]] && return 0
        sleep 1
    done
    fail "HTTPS $host$path redirected to ${actual:-missing}, expected $expected"
}

wait_https_body() {
    local expected=$1 host=$2 path=${3:-/} actual=''
    for _ in $(seq 1 45); do
        actual=$(curl --noproxy '*' --max-time 3 --silent --insecure \
            --resolve "${host}:443:127.0.0.1" "https://${host}${path}" || true)
        [[ "$actual" == "$expected" ]] && return 0
        sleep 1
    done
    fail "HTTPS $host$path returned ${actual:-missing}, expected $expected"
}

[[ $(id -u) -eq 0 ]] || fail 'integration verifier must run as root'
[[ $(uname -m) == x86_64 ]] || fail 'CrowdSec pinned engine requires an amd64 container'
[[ $(ps -p 1 -o comm=) == systemd ]] || fail 'PID 1 is not systemd'
systemctl is-system-running >/dev/null 2>&1 \
    || [[ $(systemctl is-system-running 2>/dev/null || true) == degraded ]] \
    || fail 'systemd is not ready'

# Prove the container has the network capabilities used by LNMP transactions.
ip link add lnmp-e2e-dummy type dummy
ip link set lnmp-e2e-dummy up
ip link delete lnmp-e2e-dummy
nft add table inet lnmp_e2e_probe
nft list table inet lnmp_e2e_probe >/dev/null
nft delete table inet lnmp_e2e_probe

shellcheck --severity=warning -x \
    install.sh \
    lib/*.sh \
    tools/*.sh \
    tools/lnmp \
    tests/*.sh \
    tests/integration/systemd/run.sh \
    tests/integration/systemd/verify.sh
for test_script in \
    tests/crowdsec_test.sh \
    tests/cloudflare_test.sh \
    tests/upgrade_test.sh \
    tests/security_php_opcache_test.sh; do
    bash "$test_script"
done

cat > "$REPO_DIR/lnmp.conf.local" <<'EOF'
Auto_Install='y'
Enable_Nginx_Lua='y'
Enable_Nginx_Openssl='n'
Enable_Nginx_HTTP3='n'
Enable_Nginx_Xslt='n'
Memory_Allocator='system'
EOF
chmod 0600 "$REPO_DIR/lnmp.conf.local"

cd "$REPO_DIR"
./install.sh --auto nginx

systemctl is-enabled nginx >/dev/null
systemctl is-active --quiet nginx
"$NGINX" -t
"$NGINX" -V 2>&1 | grep -Fq 'lua-nginx-module' \
    || fail 'installed Nginx does not include lua-nginx-module'
ss -lnt '( sport = :80 )' | grep -q LISTEN \
    || fail 'Nginx is not listening on port 80'

# A reload must not accept a surviving cache helper when every replacement
# worker rejects runtime initialization.
cat > /usr/local/nginx/conf/security/enforcement.d/e2e-worker-fail.conf <<'EOF'
proxy_cache_path /tmp/lnmp-e2e-cache keys_zone=lnmp_e2e_cache:1m;
init_worker_by_lua_block {
    if ngx.worker.id() ~= nil then
        os.exit(1)
    end
}
EOF
"$NGINX" -t
set +e
bash -c 'source /opt/lnmp-stack/lib/common.sh; nginx_reload_wait systemctl nginx "" /proc 8' \
    >/tmp/lnmp-e2e-worker-fail.out 2>&1
worker_fail_rc=$?
set -e
(( worker_fail_rc != 0 )) \
    || fail 'Nginx reload accepted a generation without a surviving worker'
rm -f /usr/local/nginx/conf/security/enforcement.d/e2e-worker-fail.conf
"$NGINX" -t
bash -c 'source /opt/lnmp-stack/lib/common.sh; nginx_reload_wait systemctl nginx'

# The selector is independent of CrowdSec and is safe to reconcile repeatedly.
lnmp --yes security vhost-modes
lnmp --yes security vhost-modes

for spec in \
    managed.e2e.test:managed \
    api.e2e.test:api \
    webhook.e2e.test:webhook \
    observe.e2e.test:observe \
    unmanaged.e2e.test:unmanaged; do
    host=${spec%%:*}
    mode=${spec##*:}
    lnmp --yes vhost add "$host" --rewrite none --security-mode "$mode"
    printf '%s\n' "$host" > "/home/wwwroot/$host/index.html"
    chown www:www "/home/wwwroot/$host/index.html"
    wait_http_code 200 127.0.0.1 "$host"
done

# Canonical-domain policy preserves HTTP when scheme redirection is disabled,
# exempts HTTP-01, then becomes a one-hop HTTPS redirect after SSL is enabled.
lnmp --yes vhost add canonical.e2e.test \
    --domains 'www.canonical.e2e.test' --rewrite none \
    --canonical-domain canonical.e2e.test
printf '%s\n' canonical-ok > /home/wwwroot/canonical.e2e.test/index.html
chown www:www /home/wwwroot/canonical.e2e.test/index.html
wait_http_code 200 127.0.0.1 canonical.e2e.test
wait_http_redirect 'http://canonical.e2e.test/deep/path?item=1' \
    127.0.0.1 www.canonical.e2e.test '/deep/path?item=1'
wait_http_code 404 127.0.0.1 www.canonical.e2e.test \
    '/.well-known/acme-challenge/missing-token'

lnmp --yes ssl self canonical.e2e.test
wait_http_redirect 'https://canonical.e2e.test/deep/path?item=1' \
    127.0.0.1 www.canonical.e2e.test '/deep/path?item=1'
wait_https_redirect 'https://canonical.e2e.test/deep/path?item=1' \
    www.canonical.e2e.test '/deep/path?item=1'
wait_https_body canonical-ok canonical.e2e.test
wait_http_code 404 127.0.0.1 www.canonical.e2e.test \
    '/.well-known/acme-challenge/missing-token'

lnmp --yes vhost canonical canonical.e2e.test --off
wait_https_body canonical-ok www.canonical.e2e.test
lnmp --yes vhost del canonical.e2e.test

# Fresh vhosts must reject PHP case variants and path-info before static files,
# WordPress routing, or PHP-FPM can expose or process them.
printf '%s\n' 'must-not-be-served' \
    > /home/wwwroot/managed.e2e.test/EXPOSED.PHP
chown www:www /home/wwwroot/managed.e2e.test/EXPOSED.PHP
wait_http_code 404 127.0.0.1 managed.e2e.test /EXPOSED.PHP
wait_http_code 404 127.0.0.1 managed.e2e.test /missing.pHp
wait_http_code 404 127.0.0.1 managed.e2e.test /missing.php/path-info

# Reconcile generic and path-info handlers on legacy operator vhosts using the
# real Nginx parser and reload path, then prove the transaction is idempotent.
for host in legacy-php.e2e.test legacy-pathinfo.e2e.test; do
    install -d -o www -g www "/home/wwwroot/$host"
    printf '%s\n' 'legacy-source-must-not-be-served' \
        > "/home/wwwroot/$host/EXPOSED.PHP"
    chown -R www:www "/home/wwwroot/$host"
done
cat > /usr/local/nginx/conf/enable-php-e2e-pathinfo.conf <<'EOF'
location ~ [^/]\.php(/|$)
{
    fastcgi_split_path_info ^(.+?\.php)(/.*)$;
    try_files $fastcgi_script_name =404;
    fastcgi_pass unix:/tmp/php-cgi.sock;
    include fastcgi.conf;
}
EOF
cat > /usr/local/nginx/conf/vhost/legacy-php.e2e.test.conf <<'EOF'
server {
    listen 80;
    server_name legacy-php.e2e.test;
    root /home/wwwroot/legacy-php.e2e.test;

    location ~ \.php$ {
        fastcgi_pass unix:/tmp/php-cgi.sock;
        include fastcgi.conf;
    }
}
server {
    listen 80;
    server_name legacy-pathinfo.e2e.test;
    root /home/wwwroot/legacy-pathinfo.e2e.test;

    include enable-php-e2e-pathinfo.conf;
}
EOF
"$NGINX" -t
systemctl reload nginx
lnmp --yes security php-script-guard > /tmp/lnmp-e2e-php-guard.out
php_guard_backup=$(awk '/^Backup: / {print $2}' /tmp/lnmp-e2e-php-guard.out)
[[ -n "$php_guard_backup" ]] || fail 'PHP guard repair backup was not reported'
grep -Fqx completed "${php_guard_backup}/status" \
    || fail 'PHP guard repair backup status is not completed'
assert_contains /usr/local/nginx/conf/vhost/legacy-php.e2e.test.conf \
    'location ~* \.php(?:/|$)' 'legacy PHP location was not made case-aware'
assert_contains /usr/local/nginx/conf/vhost/legacy-php.e2e.test.conf \
    'if ($uri !~ \.php$) { return 404; }' 'legacy PHP canonical-case guard is missing'
assert_contains /usr/local/nginx/conf/enable-php-e2e-pathinfo.conf \
    'location ~* [^/]\.php(/|$)' 'legacy path-info location was not made case-aware'
assert_contains /usr/local/nginx/conf/enable-php-e2e-pathinfo.conf \
    'if ($uri !~ [^/]\.php(/|$)) { return 404; }' \
    'legacy path-info canonical-case guard is missing'
lnmp --yes security php-script-guard \
    | grep -Fq 'already current' \
    || fail 'PHP guard repair is not idempotent'
wait_http_code 404 127.0.0.1 legacy-php.e2e.test /EXPOSED.PHP
wait_http_code 404 127.0.0.1 legacy-php.e2e.test /missing.pHp
wait_http_code 404 127.0.0.1 legacy-php.e2e.test /missing.php
wait_http_code 404 127.0.0.1 legacy-pathinfo.e2e.test /EXPOSED.PHP
wait_http_code 404 127.0.0.1 legacy-pathinfo.e2e.test /missing.pHp/path-info
wait_http_code 404 127.0.0.1 legacy-pathinfo.e2e.test /missing.php/path-info

lnmp --yes vhost security managed.e2e.test --mode api
assert_contains /usr/local/nginx/conf/security/vhost_modes.d/managed.e2e.test.conf \
    'managed.e2e.test api;' 'vhost mode transition was not persisted'
lnmp --yes vhost security managed.e2e.test --mode managed


# A pre-existing high-priority plugin location must not bypass the server-phase
# hardening. It continues to serve ordinary plugin assets.
cat >> /usr/local/nginx/conf/rewrite/wordpress.conf <<'EOF'
location ^~ /wp-content/plugins/ {
    try_files $uri =404;
}
location = /wp-content/plugins/example/readme.txt {
    return 200;
}
EOF
# WordPress vhosts hide plugin discovery entry points while leaving plugin
# assets and the application route available for every local security mode.
lnmp --yes vhost add wordpress.e2e.test --rewrite wordpress --security-mode managed
install -d -o www -g www \
    /home/wwwroot/wordpress.e2e.test/wp-content/plugins/example/assets
printf '%s\n' wordpress-ok > /home/wwwroot/wordpress.e2e.test/index.html
printf '%s\n' 'Stable tag: 1.2.3' \
    > /home/wwwroot/wordpress.e2e.test/wp-content/plugins/example/readme.txt
printf '%s\n' 'asset-ok' \
    > /home/wwwroot/wordpress.e2e.test/wp-content/plugins/example/assets/app.js
chown -R www:www /home/wwwroot/wordpress.e2e.test
for method in GET HEAD POST; do
    wait_http_code 404 127.0.0.1 wordpress.e2e.test \
        /wp-content/plugins/example/readme.txt "$method"
done
wait_http_code 404 127.0.0.1 wordpress.e2e.test /wp-content/plugins
wait_http_code 404 127.0.0.1 wordpress.e2e.test /wp-content/plugins/
wait_http_code 404 127.0.0.1 wordpress.e2e.test \
    '/wp-content/plugins/example/README.TXT?version=1.2.3'
wait_http_code 200 127.0.0.1 wordpress.e2e.test \
    /wp-content/plugins/example/assets/app.js
wait_http_code 200 127.0.0.1 wordpress.e2e.test

# PHP-family files under uploads are refused before PHP-FPM, including
# PATH_INFO and case variants, while ordinary uploads stay public.
install -d -o www -g www /home/wwwroot/wordpress.e2e.test/wp-content/uploads/2026
printf '%s\n' '<?php echo "must-not-run";' \
    > /home/wwwroot/wordpress.e2e.test/wp-content/uploads/2026/shell.php
printf '%s\n' '<?php echo "must-not-run";' \
    > /home/wwwroot/wordpress.e2e.test/wp-content/uploads/2026/shell.phtml
printf '%s\n' image \
    > /home/wwwroot/wordpress.e2e.test/wp-content/uploads/2026/photo.jpg
chown -R www:www /home/wwwroot/wordpress.e2e.test/wp-content/uploads
for method in GET HEAD POST; do
    wait_http_code 404 127.0.0.1 wordpress.e2e.test \
        /wp-content/uploads/2026/shell.php "$method"
done
wait_http_code 404 127.0.0.1 wordpress.e2e.test /wp-content/uploads/2026/shell.PHP
wait_http_code 404 127.0.0.1 wordpress.e2e.test /wp-content/uploads/2026/shell.phtml
wait_http_code 404 127.0.0.1 wordpress.e2e.test \
    /wp-content/uploads/2026/shell.php/extra
wait_http_code 200 127.0.0.1 wordpress.e2e.test /wp-content/uploads/2026/photo.jpg

# Reconcile the same policy on an existing host, preserve the remaining
# operator rewrite, and prove the explicit migration is idempotent.
awk '
    $0 == "# BEGIN LNMP WORDPRESS HARDENING" { managed = 1; next }
    $0 == "# END LNMP WORDPRESS HARDENING" { managed = 0; next }
    !managed { print }
' /usr/local/nginx/conf/rewrite/wordpress.conf \
    > /usr/local/nginx/conf/rewrite/wordpress.conf.legacy
mv /usr/local/nginx/conf/rewrite/wordpress.conf.legacy \
    /usr/local/nginx/conf/rewrite/wordpress.conf
"$NGINX" -t
lnmp --yes security wordpress-hardening > /tmp/lnmp-e2e-wordpress-hardening.out
wordpress_backup=$(awk '/^Backup: / {print $2}' \
    /tmp/lnmp-e2e-wordpress-hardening.out)
[[ -n "$wordpress_backup" ]] || fail 'WordPress hardening backup was not reported'
grep -Fqx completed "${wordpress_backup}/status" \
    || fail 'WordPress hardening backup status is not completed'
lnmp --yes security wordpress-hardening \
    | grep -Fq 'already current' \
    || fail 'WordPress hardening repair is not idempotent'
wait_http_code 404 127.0.0.1 wordpress.e2e.test \
    /wp-content/plugins/example/readme.txt
wait_http_code 200 127.0.0.1 wordpress.e2e.test \
    /wp-content/plugins/example/assets/app.js
wait_http_code 404 127.0.0.1 wordpress.e2e.test /wp-content/uploads/2026/shell.php
wait_http_code 200 127.0.0.1 wordpress.e2e.test /wp-content/uploads/2026/photo.jpg

# Force a generated vhost to fail the real nginx -t gate and prove rollback.
printf '%s\n' 'this_directive_does_not_exist on;' \
    > /usr/local/nginx/conf/rewrite/e2e-broken.conf
set +e
lnmp --yes vhost add rollback.e2e.test --rewrite e2e-broken --security-mode managed \
    > /tmp/lnmp-e2e-rollback.out 2>&1
rollback_rc=$?
set -e
[[ $rollback_rc -eq 75 ]] || fail "vhost rollback returned $rollback_rc instead of 75"
[[ ! -e /usr/local/nginx/conf/vhost/rollback.e2e.test.conf ]] \
    || fail 'failed vhost remained active after rollback'
[[ ! -e /usr/local/nginx/conf/security/vhost_modes.d/rollback.e2e.test.conf ]] \
    || fail 'failed vhost security mode remained after rollback'
find /var/backups/lnmp -maxdepth 2 -path '*vhost-add-rollback.e2e.test-*/status' \
    -exec grep -Fqx rolled-back {} \; -print | grep -q . \
    || fail 'real vhost rollback evidence was not retained'
rm -f /usr/local/nginx/conf/rewrite/e2e-broken.conf
"$NGINX" -t
systemctl is-active --quiet nginx

install -o www -g www -m 0640 /dev/null /home/wwwlogs/crowdsec-e2e.log
# Install and validate the real pinned CrowdSec engine, Hub content, AppSec,
# local LAPI, Lua bouncer, and systemd service. The live Hub CDN may return a
# transient 503; retry exactly once only for the documented EX_TEMPFAIL code.
set +e
lnmp --yes crowdsec install --role standalone
crowdsec_install_rc=$?
set -e
if (( crowdsec_install_rc == 75 )); then
    printf 'CrowdSec install returned EX_TEMPFAIL; retrying once after rollback.\n'
    sleep 10
    lnmp --yes crowdsec install --role standalone
elif (( crowdsec_install_rc != 0 )); then
    exit "$crowdsec_install_rc"
fi
systemctl is-enabled crowdsec >/dev/null
systemctl is-active --quiet crowdsec
systemctl is-active --quiet nginx
lnmp --yes crowdsec repair
lnmp crowdsec inspect
"$CROWDSEC" -c /etc/crowdsec/config.yaml -t -error
"$CSCLI" -c /etc/crowdsec/config.yaml lapi status
crowdsec_pid=$(systemctl show crowdsec -p MainPID --value)
nsenter -t "$crowdsec_pid" -m -- head -c 1 \
    /home/wwwlogs/crowdsec-e2e.log >/dev/null \
    || fail 'CrowdSec service sandbox cannot read Nginx logs'
printf '%s\n' \
    '127.0.0.1 - - [10/Dec/2026:01:00:00 +0000] "GET / HTTP/1.1" 200 2 "-" "lnmp-crowdsec-e2e"' \
    >> /home/wwwlogs/crowdsec-e2e.log
acquisition_seen=0
for _ in {1..20}; do
    if "$CSCLI" -c /etc/crowdsec/config.yaml metrics show acquisition \
        | awk -F '|' '$2 ~ /crowdsec-e2e[.]log/ && ($4 + 0) > 0 { found = 1 } END { exit !found }'; then
        acquisition_seen=1
        break
    fi
    sleep 0.5
done
(( acquisition_seen == 1 )) \
    || fail 'CrowdSec did not acquire the Nginx log line'
"$CSCLI" -c /etc/crowdsec/config.yaml collections list -o raw \
    > /tmp/lnmp-e2e-collections.txt
for collection in \
    crowdsecurity/nginx \
    crowdsecurity/appsec-virtual-patching \
    crowdsecurity/appsec-generic-rules \
    crowdsecurity/appsec-wordpress \
    crowdsecurity/wordpress \
    crowdsecurity/whitelist-good-actors; do
    grep -Fq "$collection" /tmp/lnmp-e2e-collections.txt \
        || fail "CrowdSec collection is missing: $collection"
done
assert_file /usr/local/nginx/conf/security/enforcement.d/crowdsec.conf \
    'CrowdSec Nginx enforcement include is missing'
assert_contains /etc/crowdsec/profiles.yaml 'type: ban' \
    'default CrowdSec profile does not emit bans'
if grep -Eiq 'captcha' /etc/crowdsec/profiles.yaml; then
    fail 'default CrowdSec profile unexpectedly emits CAPTCHA decisions'
fi

# One LAPI decision is shared by blocking modes, while observe/unmanaged and
# ACME challenge traffic keep their documented bypass behavior.
mkdir -p /home/wwwroot/managed.e2e.test/.well-known/acme-challenge
printf '%s\n' acme-ok \
    > /home/wwwroot/managed.e2e.test/.well-known/acme-challenge/probe
chown -R www:www /home/wwwroot/managed.e2e.test/.well-known
"$CSCLI" -c /etc/crowdsec/config.yaml decisions add \
    --ip 127.0.0.2 --duration 5m --type ban
wait_http_code 403 127.0.0.2 managed.e2e.test
wait_http_code 403 127.0.0.2 api.e2e.test
wait_http_code 403 127.0.0.2 webhook.e2e.test
wait_http_code 200 127.0.0.2 observe.e2e.test
wait_http_code 200 127.0.0.2 unmanaged.e2e.test
wait_http_code 200 127.0.0.2 managed.e2e.test /.well-known/acme-challenge/probe
"$CSCLI" -c /etc/crowdsec/config.yaml decisions delete --ip 127.0.0.2
wait_http_code 200 127.0.0.2 managed.e2e.test

lnmp --yes crowdsec allow add 192.0.2.10
"$CSCLI" -c /etc/crowdsec/config.yaml allowlists inspect lnmp-good-actors \
    | grep -Fq '192.0.2.10' || fail 'operator allowlist entry is missing'
lnmp --yes crowdsec rules update
grep -Eq '^result=(current|updated)$' /var/lib/lnmp/crowdsec-rules-update.state \
    || fail 'successful CrowdSec rules update state is missing'
if grep -Fqx 'result=updated' /var/lib/lnmp/crowdsec-rules-update.state; then
    find /var/backups/lnmp -maxdepth 2 -name status \
        -path '*-crowdsec-rules-*' -exec grep -Fqx completed {} \; -print | grep -q . \
        || fail 'updated CrowdSec rules backup evidence is missing'
fi
systemctl restart crowdsec nginx
systemctl is-active --quiet crowdsec
systemctl is-active --quiet nginx
lnmp crowdsec inspect
schedule_status=$(lnmp crowdsec rules schedule status)
grep -Fq 'Schedule units: not installed' <<< "$schedule_status" \
    || fail 'CrowdSec rule schedule changed without explicit opt-in'
lnmp --yes crowdsec rules schedule enable
systemctl is-enabled --quiet lnmp-crowdsec-rules-update.timer
systemctl is-active --quiet lnmp-crowdsec-rules-update.timer
systemctl start lnmp-crowdsec-rules-update.service
grep -Eq '^result=(current|updated)$' /var/lib/lnmp/crowdsec-rules-update.state \
    || fail 'scheduled CrowdSec update state is missing'
schedule_status=$(lnmp crowdsec rules schedule status)
grep -Fq 'Timer enabled: enabled' <<< "$schedule_status" \
    || fail 'enabled CrowdSec rule schedule status is incorrect'
lnmp --yes crowdsec rules schedule disable
if systemctl is-enabled --quiet lnmp-crowdsec-rules-update.timer \
        || systemctl is-active --quiet lnmp-crowdsec-rules-update.timer; then
    fail 'CrowdSec rule schedule remained enabled after disable'
fi
rm -f /home/wwwlogs/crowdsec-e2e.log
wait_http_code 200 127.0.0.1 managed.e2e.test

# Cloudflare remains an optional layer: all local protections above were
# installed and exercised before any Cloudflare state existed.
if [[ ${LNMP_E2E_CLOUDFLARE:-1} == 1 ]]; then
    [[ ! -e /usr/local/nginx/conf/security/edge.d/cloudflare-real-ip.conf ]] \
        || fail 'Cloudflare state existed before explicit opt-in'
    lnmp --yes cloudflare real-ip update
    assert_file /usr/local/nginx/conf/security/edge.d/cloudflare-real-ip.conf \
        'Cloudflare real-IP file was not installed'
    lnmp cloudflare real-ip inspect

    origin_ip=$(ip -4 -o addr show dev eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
    [[ -n "$origin_ip" ]] || fail 'container origin IP is unavailable'
    install -d -m 0755 /etc/lnmp/e2e-tls /home/wwwroot/edge.e2e.test
    printf '%s\n' edge-ok > /home/wwwroot/edge.e2e.test/index.html
    chown -R www:www /home/wwwroot/edge.e2e.test

    openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
        -subj '/CN=LNMP E2E Origin' \
        -keyout /etc/lnmp/e2e-tls/origin.key \
        -out /etc/lnmp/e2e-tls/origin.crt >/dev/null 2>&1
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
        -subj '/CN=LNMP E2E Client CA' \
        -addext 'basicConstraints=critical,CA:TRUE' \
        -keyout /etc/lnmp/e2e-tls/client-ca.key \
        -out /etc/lnmp/e2e-tls/client-ca.crt >/dev/null 2>&1
    openssl req -newkey rsa:2048 -nodes -subj '/CN=LNMP E2E Client' \
        -keyout /etc/lnmp/e2e-tls/client.key \
        -out /etc/lnmp/e2e-tls/client.csr >/dev/null 2>&1
    openssl x509 -req -days 365 \
        -in /etc/lnmp/e2e-tls/client.csr \
        -CA /etc/lnmp/e2e-tls/client-ca.crt \
        -CAkey /etc/lnmp/e2e-tls/client-ca.key \
        -CAcreateserial \
        -out /etc/lnmp/e2e-tls/client.crt >/dev/null 2>&1
    chmod 0600 /etc/lnmp/e2e-tls/*.key
    chmod 0644 /etc/lnmp/e2e-tls/*.crt /etc/lnmp/e2e-tls/*.csr

    cat > /usr/local/nginx/conf/vhost/edge.e2e.test.conf <<EOF
server {
    listen ${origin_ip}:443 ssl;
    server_name edge.e2e.test;
    root /home/wwwroot/edge.e2e.test;
    ssl_certificate /etc/lnmp/e2e-tls/origin.crt;
    ssl_certificate_key /etc/lnmp/e2e-tls/origin.key;
    location / { try_files /index.html =404; }
}
EOF
    printf '%s\n' 'edge.e2e.test managed;' \
        > /usr/local/nginx/conf/security/vhost_modes.d/edge.e2e.test.conf
    "$NGINX" -t
    systemctl reload nginx
    curl --noproxy '*' --retry 10 --retry-delay 1 --retry-all-errors \
        --resolve "edge.e2e.test:443:$origin_ip" --insecure --fail --silent \
        "https://edge.e2e.test/" | grep -Fqx edge-ok \
        || fail 'dedicated HTTPS origin is unavailable before AOP'

    lnmp --yes cloudflare aop enable edge.e2e.test \
        --ca-file /etc/lnmp/e2e-tls/client-ca.crt
    no_client_rc=0
    for _ in {1..20}; do
        set +e
        curl --noproxy '*' --resolve "edge.e2e.test:443:$origin_ip" \
            --insecure --fail --silent "https://edge.e2e.test/" >/dev/null 2>&1
        no_client_rc=$?
        set -e
        (( no_client_rc == 0 )) || break
        sleep 0.5
    done
    (( no_client_rc != 0 )) || fail 'AOP accepted a client without a certificate'
    curl --noproxy '*' --resolve "edge.e2e.test:443:$origin_ip" \
        --insecure --fail --silent \
        --cert /etc/lnmp/e2e-tls/client.crt \
        --key /etc/lnmp/e2e-tls/client.key \
        "https://edge.e2e.test/" | grep -Fqx edge-ok \
        || fail 'AOP rejected a client signed by the configured CA'

    lnmp --yes cloudflare proxy-only enable --listen "$origin_ip:443"
    systemctl is-enabled lnmp-cloudflare-proxy >/dev/null
    systemctl is-active --quiet lnmp-cloudflare-proxy
    systemctl list-dependencies nginx --plain --no-pager \
        | grep -Fq lnmp-cloudflare-proxy.service \
        || fail 'Nginx does not require the proxy-only firewall service'
    proxy_live=$(nft list table inet lnmp_cloudflare_proxy) \
        || fail 'proxy-only nftables table is missing'
    grep -Fq "ip daddr $origin_ip tcp dport 443 drop" <<< "$proxy_live" \
        || fail 'proxy-only nftables drop rule is missing'
    set +e
    curl --noproxy '*' --resolve "edge.e2e.test:443:$origin_ip" \
        --insecure --fail --silent \
        --connect-timeout 2 --max-time 3 \
        --cert /etc/lnmp/e2e-tls/client.crt \
        --key /etc/lnmp/e2e-tls/client.key \
        "https://edge.e2e.test/" >/dev/null 2>&1
    proxy_direct_rc=$?
    set -e
    (( proxy_direct_rc != 0 )) \
        || fail 'proxy-only accepted direct origin traffic'
    systemctl restart lnmp-cloudflare-proxy
    systemctl is-active --quiet lnmp-cloudflare-proxy
    set +e
    curl --noproxy '*' --resolve "edge.e2e.test:443:$origin_ip" \
        --insecure --fail --silent \
        --connect-timeout 2 --max-time 3 \
        --cert /etc/lnmp/e2e-tls/client.crt \
        --key /etc/lnmp/e2e-tls/client.key \
        "https://edge.e2e.test/" >/dev/null 2>&1
    proxy_restart_rc=$?
    set -e
    (( proxy_restart_rc != 0 )) \
        || fail 'proxy-only persistence restart stopped filtering direct traffic'
    cp /etc/lnmp/cloudflare-proxy.nft /tmp/lnmp-e2e-proxy-rules
    printf '%s\n' 'this is not valid nft syntax' >> /etc/lnmp/cloudflare-proxy.nft
    set +e
    systemctl restart lnmp-cloudflare-proxy >/dev/null 2>&1
    invalid_proxy_rc=$?
    set -e
    (( invalid_proxy_rc != 0 )) \
        || fail 'proxy-only service accepted malformed persistent rules'
    proxy_live=$(nft list table inet lnmp_cloudflare_proxy) \
        || fail 'failed proxy-only restart removed the known-good live table'
    grep -Fq "ip daddr $origin_ip tcp dport 443 drop" <<< "$proxy_live" \
        || fail 'failed proxy-only restart changed the known-good live table'
    mv /tmp/lnmp-e2e-proxy-rules /etc/lnmp/cloudflare-proxy.nft
    systemctl restart lnmp-cloudflare-proxy
    systemctl start nginx
    systemctl is-active --quiet nginx
    systemctl is-active --quiet lnmp-cloudflare-proxy
    wait_http_code 200 127.0.0.1 managed.e2e.test

    lnmp --yes cloudflare proxy-only disable --listen "$origin_ip:443"
    ! nft list table inet lnmp_cloudflare_proxy >/dev/null 2>&1 \
        || fail 'proxy-only nftables table survived disable'
    curl --noproxy '*' --resolve "edge.e2e.test:443:$origin_ip" \
        --insecure --fail --silent \
        --cert /etc/lnmp/e2e-tls/client.crt \
        --key /etc/lnmp/e2e-tls/client.key \
        "https://edge.e2e.test/" | grep -Fqx edge-ok \
        || fail 'proxy-only disable did not restore authenticated origin access'
    lnmp --yes cloudflare aop disable edge.e2e.test
    ! grep -Fq '# BEGIN LNMP CLOUDFLARE AOP' \
        /usr/local/nginx/conf/vhost/edge.e2e.test.conf \
        || fail 'AOP marker survived disable'
    [[ ! -e /etc/lnmp/cloudflare/aop/edge.e2e.test.ca.pem ]] \
        || fail 'managed AOP CA survived disable'
    curl --noproxy '*' --retry 10 --retry-delay 1 --retry-all-errors \
        --resolve "edge.e2e.test:443:$origin_ip" --insecure --fail --silent \
        "https://edge.e2e.test/" | grep -Fqx edge-ok \
        || fail 'AOP disable did not restore unauthenticated origin access'
    "$NGINX" -t
    systemctl is-active --quiet nginx
fi

printf 'PASS: real Nginx, systemd, nftables, CrowdSec, vhost, rollback, and optional Cloudflare paths\n'
