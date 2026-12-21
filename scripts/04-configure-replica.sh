#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-replica"

ip -4 addr show | grep -F '192.168.144.12/'

test -z "$(mysql -Nse 'SELECT @@GLOBAL.gtid_executed;')"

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

test -z "$(mysql -e 'SHOW REPLICA STATUS\G')"

install -m 644 \
    "$PROJECT/configs/replica/mysqld.cnf" \
    /etc/mysql/mysql.conf.d/mysqld.cnf

install -m 644 \
    "$PROJECT/configs/replica/99-otus-replica.cnf" \
    /etc/mysql/mysql.conf.d/99-otus-replica.cnf

mysqld --validate-config --user=mysql

systemctl restart mysql.service

test "$(mysql -Nse 'SELECT @@GLOBAL.server_id;')" = "2"
test "$(mysql -Nse 'SELECT @@GLOBAL.gtid_mode;')" = "ON"
test "$(mysql -Nse 'SELECT @@GLOBAL.super_read_only;')" = "1"

mysql -e "
SELECT FILTER_NAME, FILTER_RULE, CONFIGURED_BY
FROM performance_schema.replication_applier_global_filters;
"

echo "[SUCCESS] Replica configured"
