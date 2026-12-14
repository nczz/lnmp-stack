#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

source "${REPO_DIR}/lib/common.sh"
source "${REPO_DIR}/lib/mysql.sh"
LOG_FILE="${TEST_TMP}/db-client.log"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_link() {
    local link="$1" target="$2"
    [[ -L "$link" ]] || fail "missing client link: ${link}"
    [[ "$(readlink "$link")" = "$target" ]] \
        || fail "${link} points to $(readlink "$link"), expected ${target}"
}

MARIADB_PREFIX="${TEST_TMP}/mariadb"
LINK_DIR="${TEST_TMP}/bin"
mkdir -p "${MARIADB_PREFIX}/bin" "$LINK_DIR"
for client in mariadb mariadb-dump mariadb-check mariadb-admin mariadb-import; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "${MARIADB_PREFIX}/bin/${client}"
    chmod +x "${MARIADB_PREFIX}/bin/${client}"
done

_install_database_client_links mariadb "$MARIADB_PREFIX" "$LINK_DIR"
for client in mariadb mariadb-dump mariadb-check mariadb-admin mariadb-import; do
    assert_link "${LINK_DIR}/${client}" "${MARIADB_PREFIX}/bin/${client}"
done
assert_link "${LINK_DIR}/mysql" "${MARIADB_PREFIX}/bin/mariadb"
assert_link "${LINK_DIR}/mysqldump" "${MARIADB_PREFIX}/bin/mariadb-dump"
assert_link "${LINK_DIR}/mysqladmin" "${MARIADB_PREFIX}/bin/mariadb-admin"
assert_link "${LINK_DIR}/mysqlcheck" "${MARIADB_PREFIX}/bin/mariadb-check"
assert_link "${LINK_DIR}/mysqlimport" "${MARIADB_PREFIX}/bin/mariadb-import"

# Reconciliation must be idempotent and replace stale project-owned links.
ln -sfn /missing/client "${LINK_DIR}/mariadb"
_install_database_client_links mariadb "$MARIADB_PREFIX" "$LINK_DIR"
assert_link "${LINK_DIR}/mariadb" "${MARIADB_PREFIX}/bin/mariadb"

MYSQL_PREFIX="${TEST_TMP}/mysql"
mkdir -p "${MYSQL_PREFIX}/bin"
for client in mysql mysqldump mysqladmin mysqlcheck mysqlimport; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "${MYSQL_PREFIX}/bin/${client}"
    chmod +x "${MYSQL_PREFIX}/bin/${client}"
done
_install_database_client_links mysql "$MYSQL_PREFIX" "$LINK_DIR"
for client in mysql mysqldump mysqladmin mysqlcheck mysqlimport; do
    assert_link "${LINK_DIR}/${client}" "${MYSQL_PREFIX}/bin/${client}"
done

# Post-install verification must not depend on HOME to discover root credentials.
source "${REPO_DIR}/lib/verify.sh"
VERIFY_BIN="${TEST_TMP}/verify-bin"
VERIFY_MYSQL_ARGS="${TEST_TMP}/verify-mysql.args"
mkdir -p "$VERIFY_BIN"
cat > "${VERIFY_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" = 'is-active --quiet mariadb' ]]
EOF
cat > "${VERIFY_BIN}/ss" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'LISTEN 0 80 127.0.0.1:3306 0.0.0.0:*'
EOF
cat > "${VERIFY_BIN}/mysql" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$VERIFY_MYSQL_ARGS"
[[ "${1:-}" = '--defaults-extra-file=/root/.my.cnf' ]]
EOF
chmod +x "${VERIFY_BIN}/systemctl" "${VERIFY_BIN}/ss" "${VERIFY_BIN}/mysql"
DB_Type=mariadb
export VERIFY_MYSQL_ARGS
HOME='' PATH="${VERIFY_BIN}:/usr/bin:/bin" verify_all db >/dev/null
[[ $(cat "$VERIFY_MYSQL_ARGS") = '--defaults-extra-file=/root/.my.cnf -e SELECT 1;' ]] \
    || fail 'post-install verification did not use the protected root defaults file'
printf 'db_client_test: PASS\n'
