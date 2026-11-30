#!/usr/bin/env bash
# tools/backup.sh — Backup websites and databases
set -euo pipefail

BACKUP_DIR="${1:-/data/backup}"
DATE=$(date +%Y%m%d)
BACKUP_PATH="${BACKUP_DIR}/${DATE}"

mkdir -p "$BACKUP_PATH"

echo "=== LNMP Backup — ${DATE} ==="

# Backup all databases
echo "Backing up databases..."
if [[ -f /root/.my.cnf ]]; then
    MYSQL_BIN=""
    for bin in /usr/local/mariadb/bin/mariadb /usr/local/mysql/bin/mysql /usr/bin/mariadb /usr/bin/mysql; do
        [[ -x "$bin" ]] && { MYSQL_BIN="$bin"; break; }
    done
    MYSQLDUMP_BIN=""
    for bin in /usr/local/mariadb/bin/mariadb-dump /usr/local/mysql/bin/mysqldump /usr/bin/mariadb-dump /usr/bin/mysqldump; do
        [[ -x "$bin" ]] && { MYSQLDUMP_BIN="$bin"; break; }
    done
    [[ -n "$MYSQL_BIN" && -n "$MYSQLDUMP_BIN" ]] \
        || { echo "Database client commands not found." >&2; exit 69; }

    databases=$($MYSQL_BIN -N -e "SHOW DATABASES;" 2>/dev/null | grep -Ev '^(information_schema|performance_schema|sys)$')
    for db in $databases; do
        echo "  Dumping ${db}..."
        $MYSQLDUMP_BIN --single-transaction --quick "$db" | gzip > "${BACKUP_PATH}/${db}.sql.gz"
    done
    echo "Database backup complete."
else
    echo "  Skipped — /root/.my.cnf not found."
fi

# Backup website files
echo "Backing up website files..."
if [[ -d /home/wwwroot ]]; then
    wwwroot_archive="${BACKUP_PATH}/wwwroot.tar.gz"
    tar_status=0
    for attempt in 1 2; do
        tar_status=0
        tar czf "$wwwroot_archive" -C /home wwwroot || tar_status=$?
        if ((tar_status == 0)); then
            break
        fi
        if ((tar_status != 1)); then
            exit "$tar_status"
        fi
        if ((attempt == 1)); then
            echo "  Website files changed during backup; retrying once."
        fi
    done
    tar -tzf "$wwwroot_archive" >/dev/null
    if ((tar_status == 1)); then
        echo "  Warning: live website files changed during both archive passes; the readable archive was retained."
    fi
    echo "  /home/wwwroot → ${wwwroot_archive}"
fi

# Backup configs
echo "Backing up configs..."
tar czf "${BACKUP_PATH}/configs.tar.gz" \
    /usr/local/nginx/conf/ \
    /usr/local/php/etc/ \
    /etc/my.cnf \
    2>/dev/null
echo "  Configs → ${BACKUP_PATH}/configs.tar.gz"

# Cleanup old backups (keep 7 days)
find "$BACKUP_DIR" -maxdepth 1 -type d -mtime +7 -exec rm -rf {} \; 2>/dev/null

echo ""
echo "Backup complete: ${BACKUP_PATH}"
ls -lh "${BACKUP_PATH}/"
