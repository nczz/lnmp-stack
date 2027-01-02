#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    [[ "$actual" = "$expected" ]] || fail "${label}: expected '${expected}', got '${actual}'"
}

assert_line() {
    local line="$1" file="$2" label="$3"
    grep -Fqx -- "$line" "$file" || fail "${label}: missing '${line}'"
}

file_mode() {
    local file="$1" mode
    if mode=$(stat -c '%a' "$file" 2>/dev/null); then
        printf '%s' "$mode"
    else
        stat -f '%Lp' "$file"
    fi
}

ACME_HOME="${TEST_TMP}/acme"
SSL_DIR="${TEST_TMP}/ssl"
VHOST_DIR="${TEST_TMP}/vhost"
WEBROOT="${TEST_TMP}/www/http.example.com"
ACME_CALL_LOG="${TEST_TMP}/acme-calls"
DNS_AUTH_MARKER="${TEST_TMP}/dns-auth-ok"
SYSTEMCTL_BIN="${TEST_TMP}/systemctl"
SYSTEMCTL_CALL_LOG="${TEST_TMP}/systemctl-calls"
NGINX_BIN="${TEST_TMP}/nginx"
mkdir -p "$ACME_HOME/dnsapi" "$SSL_DIR" "$VHOST_DIR" "$WEBROOT"
for hook in dns_cf dns_aws dns_ali dns_dp; do
    : > "$ACME_HOME/dnsapi/${hook}.sh"
done

cat > "$ACME_HOME/acme.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
{
    printf 'CALL\n'
    for arg in "$@"; do
        printf 'ARG=%s\n' "$arg"
    done
} >> "$ACME_CALL_LOG"

is_dns=n
dns_provider=''
auto_upgrade=''
previous=''
for arg in "$@"; do
    if [[ "$previous" = '--dns' ]]; then
        dns_provider="$arg"
    elif [[ "$previous" = '--auto-upgrade' ]]; then
        auto_upgrade="$arg"
    fi
    [[ "$arg" = '--dns' ]] && is_dns=y
    previous="$arg"
done
if [[ -n "$auto_upgrade" ]]; then
    printf 'AUTO_UPGRADE=%q\n' "$auto_upgrade" >> "$ACME_HOME/account.conf"
fi

case " $* " in
    *' --issue '*)
        if [[ "$is_dns" = y ]]; then
            case "$dns_provider" in
                dns_cf)  [[ "${CF_Token:-}" = 'test-cloudflare-token' ]] || exit 86 ;;
                dns_aws) [[ "${AWS_ACCESS_KEY_ID:-}" = 'test-aws-key' && "${AWS_SECRET_ACCESS_KEY:-}" = 'test-aws-secret' ]] || exit 89 ;;
                dns_ali) [[ "${Ali_Key:-}" = 'test-ali-key' && "${Ali_Secret:-}" = 'test-ali-secret' ]] || exit 90 ;;
                dns_dp)  [[ "${DP_Id:-}" = 'test-dp-id' && "${DP_Key:-}" = 'test-dp-key' ]] || exit 91 ;;
                *) exit 92 ;;
            esac
            printf '%s\n' "$dns_provider" > "$DNS_AUTH_MARKER"
        fi
        mkdir -p "$ACME_HOME/example.com_ecc"
        printf 'SAVED_TEST=value\n' >> "$ACME_HOME/account.conf"
        printf 'Le_Domain=example.com\n' > "$ACME_HOME/example.com_ecc/example.com.conf"
        chmod 0644 "$ACME_HOME/account.conf" "$ACME_HOME/example.com_ecc/example.com.conf"
        exit "${FAKE_ACME_ISSUE_RC:-0}"
        ;;
    *' --install-cert '*)
        [[ -z "${CF_Token:-}${CF_Account_ID:-}${CF_Zone_ID:-}" ]] || exit 88
        [[ -z "${AWS_ACCESS_KEY_ID:-}${AWS_SECRET_ACCESS_KEY:-}${AWS_SESSION_TOKEN:-}${AWS_DNS_SLOWRATE:-}" ]] || exit 93
        [[ -z "${Ali_Key:-}${Ali_Secret:-}${DP_Id:-}${DP_Key:-}" ]] || exit 94
        key_file=''
        fullchain_file=''
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --key-file) key_file="$2"; shift 2 ;;
                --fullchain-file) fullchain_file="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        [[ -n "$key_file" && -n "$fullchain_file" ]] || exit 87
        mkdir -p "$(dirname "$key_file")" "$(dirname "$fullchain_file")"
        printf 'test-key\n' > "$key_file"
        printf 'test-fullchain\n' > "$fullchain_file"
        ;;
    *' --renew-all '*|*' --renew '*) exit 0 ;;
    *) exit 0 ;;
esac
EOF
cat > "$SYSTEMCTL_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SYSTEMCTL_CALL_LOG:-/dev/null}"
if [[ "${1:-}" = reload && -n "${VHOST_SIGNAL_ON_RELOAD:-}" \
        && ! -e "${VHOST_SIGNAL_GUARD:-}" ]]; then
    : > "$VHOST_SIGNAL_GUARD"
    kill "-${VHOST_SIGNAL_ON_RELOAD}" "$PPID"
fi
exit 0
EOF
cat > "$NGINX_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$ACME_HOME/acme.sh" "$SYSTEMCTL_BIN" "$NGINX_BIN"
export ACME_CALL_LOG DNS_AUTH_MARKER SYSTEMCTL_CALL_LOG
printf 'AUTO_UPGRADE=1\n' > "$ACME_HOME/account.conf"

run_ssl() {
    env LNMP_ASSUME_YES=1 \
        ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="$VHOST_DIR" \
        SYSTEMCTL_BIN="$SYSTEMCTL_BIN" NGINX_BIN="$NGINX_BIN" \
        bash "${REPO_DIR}/tools/ssl.sh" "$@"
}

CREDENTIALS="${TEST_TMP}/cloudflare.env"
printf 'CF_Token=test-cloudflare-token\nCF_Account_ID=test-account\n' > "$CREDENTIALS"
chmod 0600 "$CREDENTIALS"
DNS_OUTPUT="${TEST_TMP}/dns-output"
run_ssl install example.com --domains '*.example.com' \
    --challenge dns --dns-provider dns_cf --dns-credentials "$CREDENTIALS" \
    --dns-sleep 30 >"$DNS_OUTPUT" 2>&1
assert_line 'ARG=--dns' "$ACME_CALL_LOG" 'DNS-01 issue mode'
assert_line 'ARG=dns_cf' "$ACME_CALL_LOG" 'Cloudflare provider'
assert_line 'ARG=*.example.com' "$ACME_CALL_LOG" 'wildcard SAN'
assert_line 'ARG=--dnssleep' "$ACME_CALL_LOG" 'DNS propagation override'
assert_line 'ARG=30' "$ACME_CALL_LOG" 'DNS propagation seconds'
if grep -Fqx 'ARG=-w' "$ACME_CALL_LOG"; then
    fail 'DNS-01 must not pass a webroot challenge'
fi
[[ -f "$DNS_AUTH_MARKER" ]] || fail 'DNS provider credentials did not reach acme.sh'
[[ -s "$SSL_DIR/example.com/key.pem" && -s "$SSL_DIR/example.com/fullchain.pem" ]] \
    || fail 'DNS-01 certificate files were not installed'
assert_eq 700 "$(file_mode "$ACME_HOME")" 'ACME home permissions'
assert_eq 600 "$(file_mode "$ACME_HOME/account.conf")" 'ACME account permissions'
assert_eq 0 "$(sed -n 's/^AUTO_UPGRADE=//p' "$ACME_HOME/account.conf" | tail -n 1)" \
    'ACME upstream auto-upgrade policy'
assert_eq 600 "$(file_mode "$ACME_HOME/example.com_ecc/example.com.conf")" \
    'ACME domain permissions'
if grep -Fq 'test-cloudflare-token' "$DNS_OUTPUT"; then
    fail 'DNS credential leaked to command output'
fi

AWS_CREDENTIALS="${TEST_TMP}/route53.env"
ALI_CREDENTIALS="${TEST_TMP}/alidns.env"
DP_CREDENTIALS="${TEST_TMP}/dnspod.env"
printf 'AWS_ACCESS_KEY_ID=test-aws-key\nAWS_SECRET_ACCESS_KEY=test-aws-secret\n' > "$AWS_CREDENTIALS"
printf 'Ali_Key=test-ali-key\nAli_Secret=test-ali-secret\n' > "$ALI_CREDENTIALS"
printf 'DP_Id=test-dp-id\nDP_Key=test-dp-key\n' > "$DP_CREDENTIALS"
chmod 0600 "$AWS_CREDENTIALS" "$ALI_CREDENTIALS" "$DP_CREDENTIALS"
for provider_case in \
    "dns_aws aws.example.com ${AWS_CREDENTIALS}" \
    "dns_ali ali.example.com ${ALI_CREDENTIALS}" \
    "dns_dp dp.example.com ${DP_CREDENTIALS}"; do
    read -r provider domain credentials <<< "$provider_case"
    : > "$ACME_CALL_LOG"
    run_ssl install "$domain" --challenge dns --dns-provider "$provider" \
        --dns-credentials "$credentials" --no-vhost-update \
        >"${TEST_TMP}/${provider}-output" 2>&1
    assert_line "ARG=${provider}" "$ACME_CALL_LOG" "${provider} issue hook"
    assert_eq "$provider" "$(cat "$DNS_AUTH_MARKER")" "${provider} credentials"
done

: > "$ACME_CALL_LOG"
cat > "$VHOST_DIR/http.example.com.conf" <<EOF
server {
    listen 80;
    server_name http.example.com;
    root ${WEBROOT};
    index index.html;
}
EOF
HTTP_OUTPUT="${TEST_TMP}/http-output"
run_ssl install http.example.com --webroot "$WEBROOT" --no-vhost-update \
    >"$HTTP_OUTPUT" 2>&1
assert_line 'ARG=-w' "$ACME_CALL_LOG" 'HTTP-01 remains the default'
assert_line "ARG=${WEBROOT}" "$ACME_CALL_LOG" 'HTTP-01 webroot'
if grep -Fqx 'ARG=--dns' "$ACME_CALL_LOG"; then
    fail 'HTTP-01 unexpectedly selected a DNS provider'
fi
assert_line 'ARG=--server' "$ACME_CALL_LOG" 'explicit ACME server option'
assert_line 'ARG=letsencrypt' "$ACME_CALL_LOG" "Let's Encrypt remains the default CA"
assert_line 'ARG=--keylength' "$ACME_CALL_LOG" 'default certificate key option'
assert_line 'ARG=ec-384' "$ACME_CALL_LOG" 'recommended default certificate key type'
if grep -Fqx 'ARG=--force' "$ACME_CALL_LOG"; then
    fail 'default EC-384 issuance must not be forced'
fi

: > "$ACME_CALL_LOG"
run_ssl install http.example.com --webroot "$WEBROOT" --keytype ec-256 \
    --no-vhost-update >"${TEST_TMP}/http-ec256-output" 2>&1
assert_line 'ARG=ec-256' "$ACME_CALL_LOG" 'explicit legacy EC-256 key type'
assert_line 'ARG=--force' "$ACME_CALL_LOG" 'explicit legacy EC-256 override'

set +e
run_ssl install missing.example.com --challenge dns --dns-provider dns_cf \
    >"${TEST_TMP}/missing-credentials" 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'missing DNS credentials exit code'
[[ "$(cat "${TEST_TMP}/missing-credentials")" = *'CF_Token'* ]] \
    || fail 'missing DNS credential diagnostic must name CF_Token'

chmod 0644 "$CREDENTIALS"
set +e
run_ssl install insecure.example.com --challenge dns --dns-provider dns_cf \
    --dns-credentials "$CREDENTIALS" >"${TEST_TMP}/insecure-credentials" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'insecure DNS credential file exit code'
chmod 0600 "$CREDENTIALS"
UNKNOWN_CREDENTIALS="${TEST_TMP}/unknown-cloudflare.env"
printf 'CF_Key=not-supported\n' > "$UNKNOWN_CREDENTIALS"
chmod 0600 "$UNKNOWN_CREDENTIALS"
set +e
run_ssl install unknown-key.example.com --challenge dns --dns-provider dns_cf \
    --dns-credentials "$UNKNOWN_CREDENTIALS" >"${TEST_TMP}/unknown-credential" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'unknown DNS credential key exit code'
[[ "$(cat "${TEST_TMP}/unknown-credential")" = *'not allowed for dns_cf'* ]] \
    || fail 'unknown DNS credential diagnostic must name the provider'

set +e
run_ssl install wildcard.example.com --domains '*.example.com' \
    >"${TEST_TMP}/http-wildcard" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'HTTP-01 wildcard rejection'

set +e
run_ssl install provider.example.com --challenge dns --dns-provider dns_unknown \
    >"${TEST_TMP}/invalid-provider" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'unsupported DNS provider exit code'

set +e
run_ssl install conflict.example.com --challenge dns --dns-provider dns_cf \
    --dns-credentials "$CREDENTIALS" --webroot /tmp/conflict \
    >"${TEST_TMP}/challenge-conflict" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'DNS/webroot conflict exit code'

: > "$ACME_CALL_LOG"
run_ssl renew >"${TEST_TMP}/renew-output" 2>&1
assert_line 'ARG=--renew-all' "$ACME_CALL_LOG" 'saved DNS renewal path'

VHOST_TEST_DIR="${TEST_TMP}/vhost-integration"
mkdir -p "${VHOST_TEST_DIR}/conf" "${VHOST_TEST_DIR}/rewrite" "${VHOST_TEST_DIR}/www"
: > "${VHOST_TEST_DIR}/rewrite/none.conf"
: > "$ACME_CALL_LOG"
env LNMP_ASSUME_YES=1 \
    VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    WEBROOT_BASE="${VHOST_TEST_DIR}/www" \
    REWRITE_DIR="${VHOST_TEST_DIR}/rewrite" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    WEB_OWNER="$(id -u):$(id -g)" \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/vhost.sh" add vhost.example.com \
        --domains '*.vhost.example.com' --rewrite none --ssl \
        --challenge dns --dns-provider dns_cf --dns-credentials "$CREDENTIALS" \
        --dns-sleep 45 >"${TEST_TMP}/vhost-output" 2>&1
assert_line 'ARG=--issue' "$ACME_CALL_LOG" 'vhost SSL install dispatch'
assert_line 'ARG=--dns' "$ACME_CALL_LOG" 'vhost challenge option'
assert_line 'ARG=dns_cf' "$ACME_CALL_LOG" 'vhost provider value'
assert_line 'ARG=*.vhost.example.com' "$ACME_CALL_LOG" 'vhost wildcard SAN'
assert_line 'ARG=--dnssleep' "$ACME_CALL_LOG" 'vhost DNS sleep option'
assert_line 'ARG=45' "$ACME_CALL_LOG" 'vhost DNS sleep value'
if grep -Fqx -- 'ARG=-w' "$ACME_CALL_LOG"; then
    fail 'DNS-01 vhost integration must not pass HTTP webroot arguments'
fi
grep -Fq 'server_name vhost.example.com *.vhost.example.com;' \
    "${VHOST_TEST_DIR}/conf/vhost.example.com.conf" \
    || fail 'wildcard DNS-01 alias missing from generated vhost'
grep -Fq 'listen 443 ssl;' "${VHOST_TEST_DIR}/conf/vhost.example.com.conf" \
    || fail 'DNS-01 vhost integration did not install the HTTPS server block'
assert_eq 2 \
    "$(grep -Fc 'location ^~ /.well-known/acme-challenge/' "${VHOST_TEST_DIR}/conf/vhost.example.com.conf")" \
    'new vhost HTTP and HTTPS ACME challenge locations'
assert_eq 2 \
    "$(grep -Fc 'include php_fastcgi.conf;' "${VHOST_TEST_DIR}/conf/vhost.example.com.conf")" \
    'HTTP and HTTPS shared PHP FastCGI policy'
assert_eq 2 \
    "$(grep -Fc 'location ~* \.php(?:/|$)' "${VHOST_TEST_DIR}/conf/vhost.example.com.conf")" \
    'HTTP and HTTPS case-aware PHP locations'
assert_eq 2 \
    "$(grep -Fc 'if ($uri !~ \.php$) { return 404; }' "${VHOST_TEST_DIR}/conf/vhost.example.com.conf")" \
    'HTTP and HTTPS canonical lowercase PHP guards'
if grep -Fq 'fastcgi_pass unix:/tmp/php-cgi.sock;' \
        "${VHOST_TEST_DIR}/conf/vhost.example.com.conf"; then
    fail 'generated vhosts must not duplicate the shared PHP FastCGI policy'
fi
if grep -Fq 'return 301 https' "${VHOST_TEST_DIR}/conf/vhost.example.com.conf"; then
    fail 'vhost without --redirect must not force an HTTP redirect'
fi
: > "$ACME_CALL_LOG"
env LNMP_ASSUME_YES=1 \
    VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    WEBROOT_BASE="${VHOST_TEST_DIR}/www" \
    REWRITE_DIR="${VHOST_TEST_DIR}/rewrite" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    WEB_OWNER="$(id -u):$(id -g)" \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/vhost.sh" add redirect.example.com \
        --rewrite none --ssl --challenge dns --dns-provider dns_cf \
        --dns-credentials "$CREDENTIALS" --redirect \
        >"${TEST_TMP}/redirect-vhost-output" 2>&1
REDIRECT_CONF="${VHOST_TEST_DIR}/conf/redirect.example.com.conf"
grep -Fq "    if (\$request_uri !~ \"^/\\.well-known/acme-challenge/\") {" \
    "$REDIRECT_CONF" \
    || fail '--redirect must exempt the HTTP-01 challenge before returning 301'
assert_eq 2 "$(grep -Fc 'location ^~ /.well-known/acme-challenge/' "$REDIRECT_CONF")" \
    'HTTP and HTTPS ACME challenge locations'

: > "$ACME_CALL_LOG"
env LNMP_ASSUME_YES=1 \
    VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    WEBROOT_BASE="${VHOST_TEST_DIR}/www" \
    REWRITE_DIR="${VHOST_TEST_DIR}/rewrite" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    WEB_OWNER="$(id -u):$(id -g)" \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/vhost.sh" add canonical.example.com \
        --domains 'www.canonical.example.com' --rewrite none --ssl \
        --challenge dns --dns-provider dns_cf --dns-credentials "$CREDENTIALS" \
        --canonical-domain canonical.example.com \
        >"${TEST_TMP}/canonical-vhost-output" 2>&1
CANONICAL_CONF="${VHOST_TEST_DIR}/conf/canonical.example.com.conf"
assert_line 'ARG=www.canonical.example.com' "$ACME_CALL_LOG" \
    'canonical alias certificate SAN'
assert_eq 1 \
    "$(grep -Fc 'return 301 $scheme://canonical.example.com$request_uri;' "$CANONICAL_CONF")" \
    'HTTP scheme-preserving canonical redirect'
assert_eq 1 \
    "$(grep -Fc 'return 301 https://canonical.example.com$request_uri;' "$CANONICAL_CONF")" \
    'HTTPS canonical redirect'
assert_eq 2 "$(grep -Fc '# LNMP CANONICAL REDIRECT BEGIN' "$CANONICAL_CONF")" \
    'HTTP and HTTPS canonical redirect blocks'
assert_line '    ~^www\.canonical\.example\.com:/\.well-known/acme-challenge/ 0;' \
    "$CANONICAL_CONF" 'canonical HTTP-01 exemption'

: > "$ACME_CALL_LOG"
env LNMP_ASSUME_YES=1 \
    VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    WEBROOT_BASE="${VHOST_TEST_DIR}/www" \
    REWRITE_DIR="${VHOST_TEST_DIR}/rewrite" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    WEB_OWNER="$(id -u):$(id -g)" \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/vhost.sh" add canonical-https.example.com \
        --domains 'www.canonical-https.example.com' --rewrite none --ssl --redirect \
        --challenge dns --dns-provider dns_cf --dns-credentials "$CREDENTIALS" \
        --canonical-domain canonical-https.example.com \
        >"${TEST_TMP}/canonical-https-vhost-output" 2>&1
CANONICAL_HTTPS_CONF="${VHOST_TEST_DIR}/conf/canonical-https.example.com.conf"
assert_eq 2 \
    "$(grep -Fc 'return 301 https://canonical-https.example.com$request_uri;' "$CANONICAL_HTTPS_CONF")" \
    'one-hop HTTP and HTTPS canonical redirects'
if grep -Fq 'return 301 $scheme://canonical-https.example.com$request_uri;' \
        "$CANONICAL_HTTPS_CONF"; then
    fail 'HTTPS-forced canonical mode retained a two-hop HTTP redirect'
fi

SELF_CONF="${VHOST_TEST_DIR}/conf/self.example.com.conf"
SELF_WEBROOT="${VHOST_TEST_DIR}/www/self.example.com"
mkdir -p "$SELF_WEBROOT"
cat > "$SELF_CONF" <<EOF
server {
    listen 80;
    server_name self.example.com www.self.example.com;
    root ${SELF_WEBROOT};
    index index.html;
}
EOF
SECURITY_ROOT="${VHOST_TEST_DIR}/nginx-security"
SECURITY_MODES="${SECURITY_ROOT}/security/vhost_modes.d"
SECURITY_ENFORCEMENT="${SECURITY_ROOT}/security/enforcement.d"
SECURITY_EDGE="${SECURITY_ROOT}/security/edge.d"
mkdir -p "$SECURITY_MODES" "$SECURITY_ENFORCEMENT" "$SECURITY_EDGE"
cat > "${SECURITY_ROOT}/nginx.conf" <<'EOF'
http {
    include security/vhost_security.conf;
    include vhost/*.conf;
}
EOF
cat > "${SECURITY_ROOT}/security/vhost_security.conf" <<'EOF'
map $host $lnmp_security_mode {
    hostnames;
    default managed;
    include security/vhost_modes.d/*.conf;
}
include security/enforcement.d/*.conf;
include security/edge.d/*.conf;
EOF
cat > "${SECURITY_MODES}/self.example.com.conf" <<'EOF'
self.example.com api;
EOF
if ! env LNMP_ASSUME_YES=1 \
        ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
        LNMP_NGINX_CONF_DIR="$SECURITY_ROOT" VHOST_SECURITY_DIR="$SECURITY_MODES" \
        NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
        LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
        bash "${REPO_DIR}/tools/ssl.sh" self self.example.com \
        --domains "www.self.example.com" \
        >"${TEST_TMP}/self-output" 2>&1; then
    cat "${TEST_TMP}/self-output" >&2
    fail 'self-signed certificate command failed'
fi
assert_eq 2 "$(grep -Fc 'server_name self.example.com www.self.example.com;' "$SELF_CONF")" \
    'self-signed HTTPS aliases'
assert_line 'self.example.com api;' "${SECURITY_MODES}/self.example.com.conf" \
    'self-signed primary security mode'
assert_line 'www.self.example.com api;' "${SECURITY_MODES}/self.example.com.conf" \
    'self-signed alias security mode'
openssl x509 -in "${SSL_DIR}/self.example.com/fullchain.pem" -noout -ext subjectAltName \
    | grep -Fq 'DNS:self.example.com, DNS:www.self.example.com' \
    || fail 'self-signed certificate SANs must include vhost aliases'

sed -i \
    -e "s#${SSL_DIR}/self.example.com/fullchain.pem#${SSL_DIR}/self.example.com/fullchain.cer#" \
    -e "s#${SSL_DIR}/self.example.com/key.pem#${SSL_DIR}/self.example.com/self.example.com.key#" \
    "$SELF_CONF"
env LNMP_ASSUME_YES=1 \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    LNMP_NGINX_CONF_DIR="$SECURITY_ROOT" VHOST_SECURITY_DIR="$SECURITY_MODES" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/ssl.sh" self self.example.com \
    --domains "www.self.example.com" \
    >"${TEST_TMP}/self-reconcile-output" 2>&1
assert_line "    ssl_certificate ${SSL_DIR}/self.example.com/fullchain.pem;" "$SELF_CONF" \
    'existing HTTPS certificate path reconciliation'
assert_line "    ssl_certificate_key ${SSL_DIR}/self.example.com/key.pem;" "$SELF_CONF" \
    'existing HTTPS key path reconciliation'
grep -Fq 'Existing SSL vhost reconciled.' "${TEST_TMP}/self-reconcile-output" \
    || fail 'certificate path reconciliation must report the existing HTTPS update'

for signal_case in 'rewrite TERM' 'append INT' 'policy TERM'; do
    read -r signal_phase signal_kind <<< "$signal_case"
    SIGNAL_SSL_DOMAIN="signal-ssl-${signal_phase}.example.com"
    SIGNAL_SSL_CONF="${VHOST_TEST_DIR}/conf/${SIGNAL_SSL_DOMAIN}.conf"
    SIGNAL_SSL_MODE="${SECURITY_MODES}/${SIGNAL_SSL_DOMAIN}.conf"
    SIGNAL_SSL_WEBROOT="${VHOST_TEST_DIR}/www/${SIGNAL_SSL_DOMAIN}"
    SIGNAL_SSL_BACKUPS="${TEST_TMP}/signal-ssl-${signal_phase}-backups"
    mkdir -p "$SIGNAL_SSL_WEBROOT"
    if [[ "$signal_phase" = append ]]; then
        cat > "$SIGNAL_SSL_CONF" <<EOF
server {
    listen 80;
    server_name ${SIGNAL_SSL_DOMAIN};
    root ${SIGNAL_SSL_WEBROOT};
    index index.html;
}
EOF
    else
        cat > "$SIGNAL_SSL_CONF" <<EOF
server {
    listen 80;
    server_name ${SIGNAL_SSL_DOMAIN};
    root ${SIGNAL_SSL_WEBROOT};
    index index.html;
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl;
    server_name ${SIGNAL_SSL_DOMAIN};
    ssl_certificate ${SSL_DIR}/self.example.com/fullchain.pem;
    ssl_certificate_key ${SSL_DIR}/self.example.com/key.pem;
}
EOF
    fi
    if [[ "$signal_phase" = policy ]]; then
        printf '%s managed;\n' stale.example.com > "$SIGNAL_SSL_MODE"
    else
        printf '%s managed;\n' "$SIGNAL_SSL_DOMAIN" > "$SIGNAL_SSL_MODE"
    fi
    cp "$SIGNAL_SSL_CONF" "${SIGNAL_SSL_CONF}.before"
    cp "$SIGNAL_SSL_MODE" "${SIGNAL_SSL_MODE}.before"
    : > "$SYSTEMCTL_CALL_LOG"
    set +e
    env LNMP_ASSUME_YES=1 FORCE_REDIRECT=y \
        ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
        LNMP_NGINX_CONF_DIR="$SECURITY_ROOT" VHOST_SECURITY_DIR="$SECURITY_MODES" \
        NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
        SYSTEMCTL_CALL_LOG="$SYSTEMCTL_CALL_LOG" LNMP_BACKUP_ROOT="$SIGNAL_SSL_BACKUPS" \
        SSL_SIGNAL_AT_PHASE="$signal_phase" SSL_SIGNAL_KIND="$signal_kind" \
        SSL_SIGNAL_GUARD="${TEST_TMP}/signal-ssl-${signal_phase}.guard" \
        bash "${REPO_DIR}/tools/ssl.sh" self "$SIGNAL_SSL_DOMAIN" \
        >"${TEST_TMP}/signal-ssl-${signal_phase}.out" 2>&1
    rc=$?
    set -e
    if [[ "$signal_kind" = INT ]]; then
        assert_eq 130 "$rc" "INT during SSL ${signal_phase} exit code"
    else
        assert_eq 143 "$rc" "TERM during SSL ${signal_phase} exit code"
    fi
    cmp -s "${SIGNAL_SSL_CONF}.before" "$SIGNAL_SSL_CONF" \
        || fail "signal during SSL ${signal_phase} must restore vhost config"
    cmp -s "${SIGNAL_SSL_MODE}.before" "$SIGNAL_SSL_MODE" \
        || fail "signal during SSL ${signal_phase} must restore security mode"
    assert_line 'is-active --quiet nginx' "$SYSTEMCTL_CALL_LOG" \
        "SSL ${signal_phase} rollback verifies Nginx health"
    SIGNAL_SSL_STATUS=$(find "$SIGNAL_SSL_BACKUPS" -name status -type f -print -quit)
    assert_eq rolled-back "$(cat "$SIGNAL_SSL_STATUS")" \
        "SSL ${signal_phase} rollback status"
done

for listener_case in \
    'ipv4-listener.example.com 192.0.2.10:443' \
    'ipv6-listener.example.com [2001:db8::10]:443'; do
    read -r listener_domain listener_endpoint <<< "$listener_case"
    listener_conf="${VHOST_TEST_DIR}/conf/${listener_domain}.conf"
    listener_webroot="${VHOST_TEST_DIR}/www/${listener_domain}"
    mkdir -p "$listener_webroot"
    cat > "$listener_conf" <<EOF
server {
    listen ${listener_endpoint} ssl;
    server_name ${listener_domain};
    root ${listener_webroot};
    index index.html;
}
EOF
    env LNMP_ASSUME_YES=1 \
        ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
        NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
        LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
        bash "${REPO_DIR}/tools/ssl.sh" self "$listener_domain" \
        >"${TEST_TMP}/${listener_domain}.out" 2>&1
    assert_line "    listen ${listener_endpoint} ssl;" "$listener_conf" \
        "${listener_domain} exact HTTPS listener"
    assert_eq 1 "$(grep -Fc 'server {' "$listener_conf")" \
        "${listener_domain} must not gain a wildcard HTTPS server"
    if grep -Fq 'listen 443 ssl;' "$listener_conf"; then
        fail "${listener_domain} gained a wildcard HTTPS listener"
    fi
    assert_line "    server_name ${listener_domain};" "$listener_conf" \
        "${listener_domain} reconciled server name"
done

SIGNAL_ADD_DOMAIN="signal-add.example.com"
SIGNAL_ADD_WEBROOT="${VHOST_TEST_DIR}/www/${SIGNAL_ADD_DOMAIN}"
SIGNAL_BACKUPS="${TEST_TMP}/signal-backups"
mkdir -p "$SIGNAL_ADD_WEBROOT"
printf 'preserve\n' > "${SIGNAL_ADD_WEBROOT}/sentinel"
: > "$SYSTEMCTL_CALL_LOG"
set +e
env LNMP_ASSUME_YES=1 \
    VHOST_DIR="${VHOST_TEST_DIR}/conf" WEBROOT_BASE="${VHOST_TEST_DIR}/www" \
    REWRITE_DIR="${VHOST_TEST_DIR}/rewrite" \
    LNMP_NGINX_CONF_DIR="$SECURITY_ROOT" VHOST_SECURITY_DIR="$SECURITY_MODES" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    SYSTEMCTL_CALL_LOG="$SYSTEMCTL_CALL_LOG" \
    VHOST_SIGNAL_ON_RELOAD=INT VHOST_SIGNAL_GUARD="${TEST_TMP}/signal-add.guard" \
    WEB_OWNER="$(id -u):$(id -g)" LNMP_BACKUP_ROOT="$SIGNAL_BACKUPS" \
    bash "${REPO_DIR}/tools/vhost.sh" add "$SIGNAL_ADD_DOMAIN" --rewrite none \
    >"${TEST_TMP}/signal-add.out" 2>&1
rc=$?
set -e
assert_eq 130 "$rc" 'INT during vhost activation exit code'
[[ ! -e "${VHOST_TEST_DIR}/conf/${SIGNAL_ADD_DOMAIN}.conf" ]] \
    || fail 'INT during vhost activation must remove the activated config'
[[ ! -e "${SECURITY_MODES}/${SIGNAL_ADD_DOMAIN}.conf" ]] \
    || fail 'INT during vhost activation must remove the activated security mode'
assert_line 'preserve' "${SIGNAL_ADD_WEBROOT}/sentinel" \
    'INT during vhost activation preserves webroot'
assert_line 'is-active --quiet nginx' "$SYSTEMCTL_CALL_LOG" \
    'vhost activation rollback verifies Nginx health'
ADD_STATUS=$(find "$SIGNAL_BACKUPS" -name status -type f -print -quit)
assert_eq rolled-back "$(cat "$ADD_STATUS")" 'vhost activation rollback status'

SIGNAL_DELETE_DOMAIN="signal-delete.example.com"
SIGNAL_DELETE_CONF="${VHOST_TEST_DIR}/conf/${SIGNAL_DELETE_DOMAIN}.conf"
SIGNAL_DELETE_MODE="${SECURITY_MODES}/${SIGNAL_DELETE_DOMAIN}.conf"
SIGNAL_DELETE_WEBROOT="${VHOST_TEST_DIR}/www/${SIGNAL_DELETE_DOMAIN}"
mkdir -p "$SIGNAL_DELETE_WEBROOT"
printf 'preserve\n' > "${SIGNAL_DELETE_WEBROOT}/sentinel"
cat > "$SIGNAL_DELETE_CONF" <<EOF
server {
    listen 80;
    server_name ${SIGNAL_DELETE_DOMAIN};
    root ${SIGNAL_DELETE_WEBROOT};
}
EOF
printf '%s managed;\n' "$SIGNAL_DELETE_DOMAIN" > "$SIGNAL_DELETE_MODE"
cp "$SIGNAL_DELETE_CONF" "${TEST_TMP}/signal-delete.conf.before"
cp "$SIGNAL_DELETE_MODE" "${TEST_TMP}/signal-delete.mode.before"
rm -rf "$SIGNAL_BACKUPS"
: > "$SYSTEMCTL_CALL_LOG"
set +e
env LNMP_ASSUME_YES=1 \
    VHOST_DIR="${VHOST_TEST_DIR}/conf" WEBROOT_BASE="${VHOST_TEST_DIR}/www" \
    LNMP_NGINX_CONF_DIR="$SECURITY_ROOT" VHOST_SECURITY_DIR="$SECURITY_MODES" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    SYSTEMCTL_CALL_LOG="$SYSTEMCTL_CALL_LOG" \
    VHOST_SIGNAL_ON_RELOAD=TERM VHOST_SIGNAL_GUARD="${TEST_TMP}/signal-delete.guard" \
    LNMP_BACKUP_ROOT="$SIGNAL_BACKUPS" \
    bash "${REPO_DIR}/tools/vhost.sh" del "$SIGNAL_DELETE_DOMAIN" \
    >"${TEST_TMP}/signal-delete.out" 2>&1
rc=$?
set -e
assert_eq 143 "$rc" 'TERM during vhost removal exit code'
cmp -s "${TEST_TMP}/signal-delete.conf.before" "$SIGNAL_DELETE_CONF" \
    || fail 'TERM during vhost removal must restore the config'
cmp -s "${TEST_TMP}/signal-delete.mode.before" "$SIGNAL_DELETE_MODE" \
    || fail 'TERM during vhost removal must restore the security mode'
assert_line 'preserve' "${SIGNAL_DELETE_WEBROOT}/sentinel" \
    'TERM during vhost removal preserves webroot'
assert_line 'is-active --quiet nginx' "$SYSTEMCTL_CALL_LOG" \
    'vhost removal rollback verifies Nginx health'
DELETE_STATUS=$(find "$SIGNAL_BACKUPS" -name status -type f -print -quit)
assert_eq rolled-back "$(cat "$DELETE_STATUS")" 'vhost removal rollback status'

AOP_DOMAIN="aop-delete.example.com"
AOP_CONF="${VHOST_TEST_DIR}/conf/${AOP_DOMAIN}.conf"
AOP_DIR="${TEST_TMP}/aop"
mkdir -p "$AOP_DIR"
cat > "$AOP_CONF" <<EOF
server {
    listen 192.0.2.10:443 ssl;
    server_name ${AOP_DOMAIN};
    # BEGIN LNMP CLOUDFLARE AOP
    ssl_client_certificate ${AOP_DIR}/${AOP_DOMAIN}.ca.pem;
    ssl_verify_client on;
    # END LNMP CLOUDFLARE AOP
}
EOF
set +e
env LNMP_ASSUME_YES=1 VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    VHOST_SECURITY_DIR="$SECURITY_MODES" CLOUDFLARE_AOP_DIR="$AOP_DIR" \
    bash "${REPO_DIR}/tools/vhost.sh" del "$AOP_DOMAIN" \
    >"${TEST_TMP}/aop-delete.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'vhost deletion with managed AOP marker exit code'
grep -Fq 'disable proxy-only, then disable AOP' "${TEST_TMP}/aop-delete.out" \
    || fail 'AOP-protected deletion must instruct proxy-only then AOP disablement'
[[ -f "$AOP_CONF" ]] || fail 'AOP-protected vhost config must be preserved'
grep -v 'LNMP CLOUDFLARE AOP\|ssl_client_certificate\|ssl_verify_client' \
    "$AOP_CONF" > "${AOP_CONF}.without-marker"
mv "${AOP_CONF}.without-marker" "$AOP_CONF"
: > "${AOP_DIR}/${AOP_DOMAIN}.ca.pem"
set +e
env LNMP_ASSUME_YES=1 VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    VHOST_SECURITY_DIR="$SECURITY_MODES" CLOUDFLARE_AOP_DIR="$AOP_DIR" \
    bash "${REPO_DIR}/tools/vhost.sh" del "$AOP_DOMAIN" \
    >"${TEST_TMP}/aop-ca-delete.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'vhost deletion with managed AOP CA exit code'
[[ -f "$AOP_CONF" ]] || fail 'AOP CA-protected vhost config must be preserved'

rm -f "$AOP_CONF"
set +e
env LNMP_ASSUME_YES=1 VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    VHOST_SECURITY_DIR="$SECURITY_MODES" CLOUDFLARE_AOP_DIR="$AOP_DIR" \
    bash "${REPO_DIR}/tools/vhost.sh" del "$AOP_DOMAIN" \
    >"${TEST_TMP}/aop-orphan-ca-delete.out" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'vhost deletion with orphaned managed AOP CA exit code'
grep -Fq 'disable proxy-only, then disable AOP' \
    "${TEST_TMP}/aop-orphan-ca-delete.out" \
    || fail 'orphaned AOP CA deletion must instruct proxy-only then AOP disablement'

LEGACY_CONF="${VHOST_TEST_DIR}/conf/legacy.example.com.conf"
cat > "$LEGACY_CONF" <<'EOF'
server {
    listen 80;
    server_name legacy.example.com;
    root /tmp/legacy;
    index index.html;

    return 301 https://$host$request_uri;

    location ^~ /.well-known/acme-challenge/ {
        allow all;
    }
}
server {
    listen 443 ssl;
    server_name legacy.example.com;
    root /tmp/legacy;
    index index.html;

    location ~ /\. {
        deny all;
    }
}
EOF
env LNMP_ASSUME_YES=1 \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/ssl.sh" repair >"${TEST_TMP}/repair-output" 2>&1
assert_eq 2 "$(grep -Fc 'location ^~ /.well-known/acme-challenge/' "$LEGACY_CONF")" \
    'legacy HTTP and HTTPS ACME challenge locations'
if grep -Fqx "    return 301 https://\$host\$request_uri;" "$LEGACY_CONF"; then
    fail 'legacy server-level redirect was not migrated'
fi
grep -Fq "    if (\$request_uri !~ \"^/\\.well-known/acme-challenge/\") {" \
    "$LEGACY_CONF" \
    || fail 'legacy redirect migration must exempt the HTTP-01 challenge'
grep -Fq 'Backup:' "${TEST_TMP}/repair-output" \
    || fail 'repair output must identify the migration backup'
cp "$LEGACY_CONF" "${TEST_TMP}/legacy.after"
env LNMP_ASSUME_YES=1 \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/ssl.sh" repair >"${TEST_TMP}/repair-second-output" 2>&1
cmp -s "${TEST_TMP}/legacy.after" "$LEGACY_CONF" \
    || fail 'vhost repair must be idempotent'
grep -Fq 'no migration required' "${TEST_TMP}/repair-second-output" \
    || fail 'idempotent repair must report that no migration is required'

SPLIT_CONF="${VHOST_TEST_DIR}/conf/split-legacy.example.com.conf"
cat > "$SPLIT_CONF" <<'EOF'
server
    {
        listen 80;
        server_name split-legacy.example.com;
        root /tmp/split-legacy;
        index index.html;
        if ($scheme = http) {
            return 301 https://$server_name$request_uri;
        }
        location ~ /.well-known {
            allow all;
        }
    }
server
    {
        listen 443 ssl;
        server_name split-legacy.example.com;
        root /tmp/split-legacy;
        index index.html;
        ssl_certificate /usr/local/nginx/conf/ssl/split-legacy.example.com/fullchain.cer;
        location ~ /.well-known {
            allow all;
        }
    }
EOF
env LNMP_ASSUME_YES=1 \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/backups" \
    bash "${REPO_DIR}/tools/ssl.sh" repair >"${TEST_TMP}/split-repair-output" 2>&1
assert_eq 2 "$(grep -Fc 'location ^~ /.well-known/acme-challenge/' "$SPLIT_CONF")" \
    'split legacy HTTP and HTTPS ACME challenge locations'
if grep -Fq 'if ($scheme = http)' "$SPLIT_CONF"; then
    fail 'split legacy scheme redirect was not migrated'
fi
grep -Fq 'if ($request_uri !~ "^/\.well-known/acme-challenge/") {' "$SPLIT_CONF" \
    || fail 'split legacy redirect migration must exempt HTTP-01'
grep -Fq 'return 301 https://$server_name$request_uri;' "$SPLIT_CONF" \
    || fail 'split legacy redirect target was not preserved'
grep -Fq 'Backup:' "${TEST_TMP}/split-repair-output" \
    || fail 'split legacy repair output must identify the migration backup'

ROLLBACK_CONF="${VHOST_TEST_DIR}/conf/rollback.example.com.conf"
cat > "$ROLLBACK_CONF" <<'EOF'
server {
    listen 80;
    server_name rollback.example.com;
    root /tmp/rollback;
    index index.html;
    return 301 https://$host$request_uri;
}
server {
    listen 443 ssl;
    server_name rollback.example.com;
    root /tmp/rollback;
    index index.html;
}
EOF
cp "$ROLLBACK_CONF" "${TEST_TMP}/rollback.before"
FAIL_NGINX_BIN="${TEST_TMP}/nginx-fail"
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAIL_NGINX_BIN"
chmod +x "$FAIL_NGINX_BIN"
set +e
env LNMP_ASSUME_YES=1 \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    NGINX_BIN="$FAIL_NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/rollback-backups" \
    bash "${REPO_DIR}/tools/ssl.sh" repair >"${TEST_TMP}/rollback-output" 2>&1
rc=$?
set -e
assert_eq 69 "$rc" 'failed Nginx validation exit code'
cmp -s "${TEST_TMP}/rollback.before" "$ROLLBACK_CONF" \
    || fail 'failed Nginx validation must restore the original vhost'
grep -Fq 'original files were restored' "${TEST_TMP}/rollback-output" \
    || fail 'rollback diagnostic must identify restoration'

MIXED_CONF="${VHOST_TEST_DIR}/conf/mixed-legacy.example.com.conf"
cat > "$MIXED_CONF" <<'EOF'
server {
    listen 80;
    listen 443 ssl;
    server_name mixed-legacy.example.com;
    ssl_certificate /usr/local/nginx/conf/ssl/mixed-legacy.example.com/fullchain.cer;
    if ($scheme = http) {
        return 301 https://$host$request_uri;
    }
}
EOF
cp "$MIXED_CONF" "${TEST_TMP}/mixed.before"
set +e
env LNMP_ASSUME_YES=1 \
    ACME_HOME="$ACME_HOME" SSL_DIR="$SSL_DIR" VHOST_DIR="${VHOST_TEST_DIR}/conf" \
    NGINX_BIN="$NGINX_BIN" SYSTEMCTL_BIN="$SYSTEMCTL_BIN" \
    LNMP_BACKUP_ROOT="${TEST_TMP}/mixed-backups" \
    bash "${REPO_DIR}/tools/ssl.sh" repair >"${TEST_TMP}/mixed-output" 2>&1
rc=$?
set -e
assert_eq 64 "$rc" 'mixed HTTP/HTTPS redirect refusal code'
cmp -s "${TEST_TMP}/mixed.before" "$MIXED_CONF" \
    || fail 'mixed HTTP/HTTPS redirect refusal changed the vhost'
[[ ! -e "${TEST_TMP}/mixed-backups" ]] \
    || fail 'mixed HTTP/HTTPS redirect refusal created a transaction'
grep -Fq 'Cannot safely repair a mixed HTTP/HTTPS' "${TEST_TMP}/mixed-output" \
    || fail 'mixed HTTP/HTTPS redirect refusal diagnostic missing'
rm -f "$MIXED_CONF"



# Fresh acme.sh bootstrap consumes the dedicated source cache, not the checkout.
(
    export ACME_HOME="${TEST_TMP}/acme-bootstrap/home"
    export ACME_BIN="${ACME_HOME}/acme.sh"
    export LNMP_SOURCE_CACHE_ROOT="${TEST_TMP}/acme-bootstrap/cache"
    export LNMP_STATE_DIR="${TEST_TMP}/acme-bootstrap/state"
    source "${REPO_DIR}/tools/ssl.sh"
    mkdir -p "$LNMP_SOURCE_CACHE_ROOT" "${TEST_TMP}/acme-bootstrap/stage/acme.sh-${ACME_SH_VER}"
    cat > "${TEST_TMP}/acme-bootstrap/stage/acme.sh-${ACME_SH_VER}/acme.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
home=''
auto_upgrade=''
previous=''
for arg in "$@"; do
    if [[ "$previous" = '--home' ]]; then
        home="$arg"
    elif [[ "$previous" = '--auto-upgrade' ]]; then
        auto_upgrade="$arg"
    fi
    previous="$arg"
done
if [[ " $* " = *" --install "* ]]; then
    mkdir -p "$home"
    cp "$0" "$home/acme.sh"
    chmod 0700 "$home/acme.sh"
fi
if [[ -n "$auto_upgrade" ]]; then
    printf 'AUTO_UPGRADE=%q\n' "$auto_upgrade" >> "$home/account.conf"
fi
EOF
    chmod +x "${TEST_TMP}/acme-bootstrap/stage/acme.sh-${ACME_SH_VER}/acme.sh"
    tar -czf "${LNMP_SOURCE_CACHE_ROOT}/$(basename "$ACME_SH_URL")" \
        -C "${TEST_TMP}/acme-bootstrap/stage" "acme.sh-${ACME_SH_VER}"
    download_src() {
        [[ "$1" = acme.sh && -f "${LNMP_SOURCE_CACHE_ROOT}/$(basename "$2")" ]]
    }
    crontab() {
        if [[ "${1:-}" = - ]]; then cat >/dev/null; return 0; fi
        return 1
    }
    _ensure_acme ''
    [[ -x "$ACME_BIN" ]] || fail 'dedicated-cache acme.sh bootstrap failed'
    grep -Fqx "ACME_SH=${ACME_SH_VER}" "$LNMP_VERSION_STATE" \
        || fail 'acme.sh bootstrap did not record the installed version'
    grep -Fqx 'AUTO_UPGRADE=0' "$ACME_HOME/account.conf" \
        || fail 'acme.sh bootstrap did not disable upstream auto-upgrades'
)
printf 'ssl_test: PASS\n'
