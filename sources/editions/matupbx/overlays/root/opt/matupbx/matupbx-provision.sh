#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# First-boot provisioning for MatuPBX.
#
# The ISO ships with placeholder credentials (CHANGEME) in
# /var/www/html/matupbx/includes/setup.conf, /etc/asterisk/{manager,ari,
# res_odbc}.conf and in the MariaDB `snep` account. This script replaces
# every one of them with a random per-installation secret, so two MatuPBX
# appliances never share a credential.
#
# It also applies the firewall policy: the web UI is reachable from private
# networks, everything else (AMI 5038, ARI/HTTP 8088, SIP before any trunk is
# configured) is denied by default.
#
# Idempotent: the marker file short-circuits a second run. Runs before
# asterisk/httpd start (see matupbx-provision.service ordering).
set -euo pipefail

APP=/var/www/html/matupbx
SETUP=$APP/includes/setup.conf
ASTERISK_ETC=/etc/asterisk
SECRETS_DIR=/etc/matupbx
SECRETS=$SECRETS_DIR/secrets
FIRST_LOGIN=/var/lib/matupbx/first-login.txt
MARKER=$SECRETS_DIR/.provisioned
SOCKET=/run/mysqld/mysqld.sock

log() { echo "[matupbx-provision] $*"; }
die() { echo "[matupbx-provision] FATAL: $*" >&2; exit 1; }

if [[ -f $MARKER ]]; then
    exit 0
fi
[[ -f $SETUP ]] || die "$SETUP not found"

MYSQL=$(command -v mariadb || command -v mysql || true)
[[ -n $MYSQL ]] || die "MariaDB client not found"

# --- 1. secrets -------------------------------------------------------------
gen_secret() {
    # 32 chars of [A-Za-z0-9]; no shell/PHP/INI metacharacters, so the value
    # can be written into setup.conf, Asterisk configs and SQL unescaped.
    local s
    # head closes the pipe early, so `tr` dies with SIGPIPE and pipefail
    # reports 141 — that is expected, the 32 bytes are already collected.
    s=$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 32) || true
    [[ ${#s} -eq 32 ]] || die "could not read /dev/urandom"
    printf '%s' "$s"
}

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

# First-login handoff lives outside /root so ProtectHome=true can stay on.
mkdir -p /var/lib/matupbx
chmod 700 /var/lib/matupbx

if [[ ! -f $SECRETS ]]; then
    umask 077
    {
        echo "DB_PASSWORD=$(gen_secret)"
        echo "AMI_SECRET=$(gen_secret)"
        echo "ARI_SECRET=$(gen_secret)"
        echo "SESSION_SECRET=$(gen_secret)"
        echo "ADMIN_PASSWORD=$(gen_secret)"
    } >"$SECRETS"
    chmod 600 "$SECRETS"
    log "generated per-installation secrets in $SECRETS"
fi

# shellcheck disable=SC1090
. "$SECRETS"
: "${DB_PASSWORD:?}" "${AMI_SECRET:?}" "${ARI_SECRET:?}" \
  "${SESSION_SECRET:?}" "${ADMIN_PASSWORD:?}"

# --- 2. wait for MariaDB ----------------------------------------------------
wait_for_db() {
    local i
    for i in $(seq 1 90); do
        [[ -S $SOCKET ]] || { sleep 1; continue; }
        if "$MYSQL" --socket="$SOCKET" -e 'SELECT 1' >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}
wait_for_db || die "MariaDB did not answer on $SOCKET"

# --- 3. database accounts ---------------------------------------------------
# The application account gets rights on its own schema only: no global
# privileges, no GRANT OPTION. Installs baked from the legacy SNEP
# database.sql carry the old superuser grant, so revoke it explicitly here.
"$MYSQL" --socket="$SOCKET" <<SQL || die "cannot provision database accounts"
CREATE DATABASE IF NOT EXISTS snep CHARACTER SET utf8 COLLATE utf8_general_ci;
CREATE USER IF NOT EXISTS 'snep'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER 'snep'@'localhost' IDENTIFIED BY '${DB_PASSWORD}';
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'snep'@'localhost';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, INDEX, ALTER, CREATE TEMPORARY TABLES,
      LOCK TABLES, EXECUTE, CREATE VIEW, SHOW VIEW, CREATE ROUTINE, ALTER ROUTINE,
      REFERENCES ON \`snep\`.* TO 'snep'@'localhost';
FLUSH PRIVILEGES;
SQL

# The admin password is hashed into the users table by matupbx-db-init.sh:
# this unit runs before the schema is guaranteed to exist, and an UPDATE on a
# missing table would abort provisioning halfway through.
# --- 4. Asterisk credentials ------------------------------------------------
# Replace `key = value` inside one [section] of an Asterisk config without
# touching other sections or comments.
set_ini_key() {
    local file="$1" section="$2" key="$3" value="$4" tmp
    tmp=$(mktemp)
    awk -v want="$section" -v key="$key" -v value="$value" '
        /^[[:space:]]*\[/ {
            header = $0
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", header)
            inside = (header == "[" want "]")
        }
        inside && $0 ~ "^[[:space:]]*" key "[[:space:]]*=>" {
            print key " => " value
            next
        }
        inside && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            print key " = " value
            next
        }
        { print }
    ' "$file" >"$tmp"
    cat "$tmp" >"$file"
    rm -f "$tmp"
}

verify_contains() {
    local file="$1" needle="$2" what="$3"
    grep -Fq -- "$needle" "$file" || die "$what was not rewritten in $file"
}

if [[ -f $ASTERISK_ETC/manager.conf ]]; then
    set_ini_key "$ASTERISK_ETC/manager.conf" snep secret "$AMI_SECRET"
    # AMI is consumed by the web app on loopback; ARI/HTTP are unused.
    set_ini_key "$ASTERISK_ETC/manager.conf" general bindaddr 127.0.0.1
    set_ini_key "$ASTERISK_ETC/manager.conf" general webenabled no
    verify_contains "$ASTERISK_ETC/manager.conf" "secret = $AMI_SECRET" "AMI secret"
    verify_contains "$ASTERISK_ETC/manager.conf" "bindaddr = 127.0.0.1" "AMI bind address"
    verify_contains "$ASTERISK_ETC/manager.conf" "webenabled = no" "AMI web interface"
fi
if [[ -f $ASTERISK_ETC/ari.conf ]]; then
    set_ini_key "$ASTERISK_ETC/ari.conf" snepari password "$ARI_SECRET"
    set_ini_key "$ASTERISK_ETC/ari.conf" general enabled no
    verify_contains "$ASTERISK_ETC/ari.conf" "password = $ARI_SECRET" "ARI password"
    verify_contains "$ASTERISK_ETC/ari.conf" "enabled = no" "ARI enable flag"
fi
# res_odbc.conf: the connection section is [snep] and it points at the DSN
# named MySQL-snep, whose credentials live in /etc/odbc.ini.
if [[ -f $ASTERISK_ETC/res_odbc.conf ]]; then
    set_ini_key "$ASTERISK_ETC/res_odbc.conf" snep password "$DB_PASSWORD"
    grep -Eq "^[[:space:]]*password[[:space:]]*(=>|=)[[:space:]]*${DB_PASSWORD}$" \
        "$ASTERISK_ETC/res_odbc.conf" \
        || die "ODBC password was not rewritten in $ASTERISK_ETC/res_odbc.conf"
fi
if [[ -f /etc/odbc.ini ]]; then
    # odbc.ini uses "Key = value" with spaces and holds the same DSN password.
    set_ini_key /etc/odbc.ini MySQL-snep Password "$DB_PASSWORD"
    chown root:asterisk /etc/odbc.ini
    chmod 0640 /etc/odbc.ini
    grep -Eq "^[[:space:]]*Password[[:space:]]*=[[:space:]]*${DB_PASSWORD}$" /etc/odbc.ini \
        || die "ODBC DSN password was not rewritten in /etc/odbc.ini"
fi

# --- 5. application configuration -------------------------------------------
# setup.conf is read by the PHP app (parse_ini_file) and written back by the
# parameters screen, so the values must stay quoted strings.
# The INI keys are nested (Zend_Config_Ini turns "db.password" inside
# [ambiente] into config->ambiente->db->password), so a key must be written
# with the name the app reads, inside the right section.
set_conf_key() {
    local section="$1" key="$2" value="$3"
    if grep -qE "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$SETUP"; then
        sed -i -E "s|^[[:space:]]*${key//./\\.}[[:space:]]*=.*|${key} = \"${value}\"|" "$SETUP"
    else
        sed -i -E "/^\[${section}\]/a ${key} = \"${value}\"" "$SETUP"
    fi
}

set_conf_key ambiente db.password "$DB_PASSWORD"
set_conf_key ambiente pass_sock "$AMI_SECRET"
set_conf_key system session_secret "$SESSION_SECRET"
verify_contains "$SETUP" "db.password = \"$DB_PASSWORD\"" "application database password"
verify_contains "$SETUP" "pass_sock = \"$AMI_SECRET\"" "application AMI password"
verify_contains "$SETUP" "session_secret = \"$SESSION_SECRET\"" "application session secret"
chown root:asterisk "$SETUP"
chmod 0640 "$SETUP"

# --- 6. firewall ------------------------------------------------------------
# Private networks reach the admin UI over HTTP; AMI (5038), ARI/HTTP (8088)
# and everything else stay closed to the network. Add rules explicitly for
# remote branches, never by opening 5038/8088.
if command -v ufw >/dev/null 2>&1; then
    ufw --force default deny incoming >/dev/null
    ufw --force default allow outgoing >/dev/null
    for net in 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        ufw allow from "$net" to any port 80 proto tcp >/dev/null
    done
    ufw --force enable >/dev/null
    log "firewall enabled: HTTP from RFC1918 only, AMI/ARI closed"
fi

# --- 7. first-login handoff -------------------------------------------------
umask 077
{
    echo "MatuPBX — credenciais geradas na primeira inicialização"
    echo
    echo "Painel:      http://<ip-deste-servidor>/matupbx"
    echo "Usuário:     admin"
    echo "Senha:       $ADMIN_PASSWORD"
    echo
    echo "Troque a senha no primeiro login. Todos os segredos desta instalação"
    echo "estão em $SECRETS (root, modo 600)."
} >"$FIRST_LOGIN"
chmod 600 "$FIRST_LOGIN"

umask 022
touch "$MARKER"
log "done (secrets in $SECRETS, first login in $FIRST_LOGIN)"
