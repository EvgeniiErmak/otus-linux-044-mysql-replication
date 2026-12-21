#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export MYSQL_HISTFILE=/dev/null

umask 077

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SECRET_DIR="/root/.otus-mysql-secrets"
SECRET="$SECRET_DIR/replication-password"

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-master"

test "$(mysql -Nse "
SELECT COUNT(*)
FROM information_schema.schemata
WHERE schema_name NOT IN (
    'mysql',
    'sys',
    'performance_schema',
    'information_schema'
);
")" = "0"

test "$(mysql -Nse "
SELECT COUNT(*)
FROM mysql.user
WHERE User = 'repl';
")" = "0"

ip -4 addr show | grep -F '192.168.144.11/'

install -m 644 \
    "$PROJECT/configs/master/mysqld.cnf" \
    /etc/mysql/mysql.conf.d/mysqld.cnf

install -m 644 \
    "$PROJECT/configs/master/99-otus-master.cnf" \
    /etc/mysql/mysql.conf.d/99-otus-master.cnf

mysqld --validate-config --user=mysql

systemctl restart mysql.service

test "$(mysql -Nse 'SELECT @@GLOBAL.gtid_mode;')" = "ON"
test "$(mysql -Nse 'SELECT @@GLOBAL.server_id;')" = "1"

install -d -m 700 "$SECRET_DIR"

test ! -e "$SECRET"

PASSWORD="$(openssl rand -hex 16)"

printf '%s\n' "$PASSWORD" > "$SECRET"

chmod 600 "$SECRET"

printf '%s\n' \
    "CREATE USER 'repl'@'192.168.144.12'" \
    "IDENTIFIED WITH caching_sha2_password" \
    "BY '$PASSWORD' REQUIRE SSL;" \
    "GRANT REPLICATION SLAVE ON *.* TO 'repl'@'192.168.144.12';" |
    mysql --protocol=socket -uroot

unset PASSWORD

mysql -e "
SHOW GRANTS FOR 'repl'@'192.168.144.12';
SHOW BINARY LOG STATUS;
"

echo "[SUCCESS] Master configured"
