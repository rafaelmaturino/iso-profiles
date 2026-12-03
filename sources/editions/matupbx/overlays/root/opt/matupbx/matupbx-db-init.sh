#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# First-boot fallback: the ISO build bakes the schema into the image, so this
# only does work if the database is missing or empty (e.g. the user wiped
# /var/lib/mysql, or a build skipped the bake step).
set -euo pipefail

APP=/var/www/html/matupbx
DBDIR=$APP/install/database
SOCKET=/run/mysqld/mysqld.sock

log() { echo "[matupbx-init] $*"; }

MYSQL=$(command -v mariadb || command -v mysql || true)
[[ -n $MYSQL ]] || { echo "[matupbx-init] FATAL: MariaDB client not found" >&2; exit 1; }

# matupbx-provision.service starts before this unit, but MariaDB itself may
# still be opening the socket on a slow first boot. Retry instead of racing it
# (the previous version piped every import into a socket that might not exist
# yet and "succeeded" with an empty database).
for _ in $(seq 1 90); do
    if [[ -S $SOCKET ]] && "$MYSQL" --socket="$SOCKET" -e 'SELECT 1' >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
"$MYSQL" --socket="$SOCKET" -e 'SELECT 1' >/dev/null 2>&1 \
    || { echo "[matupbx-init] FATAL: MariaDB did not answer on $SOCKET" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Admin password rotation.
#
# matupbx-provision.sh generates the password and stores it in
# /etc/matupbx/secrets, but it runs before the schema exists, so the account
# row can only be updated here — after the import above, or on every boot when
# the schema was baked into the image.
# ---------------------------------------------------------------------------
rotate_admin_password() {
    [[ -f /etc/matupbx/secrets ]] || return 0
    # shellcheck disable=SC1091
    . /etc/matupbx/secrets
    [[ -n ${ADMIN_PASSWORD:-} ]] || return 0

    # Installs created before the bcrypt change still have VARCHAR(45); a
    # 60-character hash would be truncated (or rejected in STRICT mode) and
    # the admin login would break after the rotation below.
    "$MYSQL" --socket="$SOCKET" snep -e \
        "ALTER TABLE users MODIFY password VARCHAR(255) NOT NULL;" 2>/dev/null || true

    local current hash
    current=$("$MYSQL" --socket="$SOCKET" -N -e \
        "SELECT password FROM snep.users WHERE name='admin'" 2>/dev/null || true)
    # Placeholder seeded by system_data.sql, or a legacy md5 digest, or a
    # password that predates this boot's secrets file.
    if [[ $current == '!' || $current =~ ^[0-9a-f]{32}$ || -z $current ]]; then
        hash=$(MATUPBX_ADMIN_PASSWORD="$ADMIN_PASSWORD" php -r \
            'echo password_hash(getenv("MATUPBX_ADMIN_PASSWORD"), PASSWORD_DEFAULT);')
        [[ -n $hash ]] || { log "could not hash the admin password"; return 1; }
        "$MYSQL" --socket="$SOCKET" snep \
            -e "UPDATE users SET password='${hash}', updated=NOW() WHERE name='admin';" \
            || return 1
        log "admin password set from /etc/matupbx/secrets"
    fi
}

tables=$("$MYSQL" --socket="$SOCKET" -N \
    -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='snep'" 2>/dev/null || echo 0)
if [[ ${tables:-0} -gt 0 ]]; then
    rotate_admin_password || true
    exit 0
fi

# MariaDB 13 defaults to STRICT mode and SNEP's 2017 schema omits columns such
# as `users.dashboard` without defaults (ERROR 1364). The bake path in
# chroot-setup.sh does the same; without this the fallback could never rebuild
# a database, which is the only reason this unit exists.
"$MYSQL" --socket="$SOCKET" -e "SET GLOBAL sql_mode='';"

"$MYSQL" --socket="$SOCKET" < "$DBDIR/database.sql"
"$MYSQL" --socket="$SOCKET" snep < "$DBDIR/schema.sql"
"$MYSQL" --socket="$SOCKET" snep < "$DBDIR/system_data.sql"
"$MYSQL" --socket="$SOCKET" snep < "$DBDIR/core-cnl.sql"
if [[ -f $APP/modules/billing/install/schema.sql ]]; then
    "$MYSQL" --socket="$SOCKET" snep < "$APP/modules/billing/install/schema.sql"
fi
if [[ -f $APP/modules/loguser/install/schema.sql ]]; then
    "$MYSQL" --socket="$SOCKET" snep < "$APP/modules/loguser/install/schema.sql"
fi

# The account password and least-privilege grants come from provisioning; on a
# rebuild after provisioning ran, re-apply them so the app keeps connecting.
if [[ -f /etc/matupbx/secrets ]]; then
    # shellcheck disable=SC1091
    . /etc/matupbx/secrets
    "$MYSQL" --socket="$SOCKET" <<SQL || true
ALTER USER 'snep'@'localhost' IDENTIFIED BY '${DB_PASSWORD:-CHANGEME}';
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'snep'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, INDEX, ALTER, CREATE TEMPORARY TABLES,
      LOCK TABLES, EXECUTE, CREATE VIEW, SHOW VIEW, CREATE ROUTINE, ALTER ROUTINE,
      REFERENCES ON \`snep\`.* TO 'snep'@'localhost';
FLUSH PRIVILEGES;
SQL
fi

rotate_admin_password || true
log "database imported"
