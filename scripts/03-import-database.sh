#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-master"

test "$(mysql -Nse 'SELECT @@GLOBAL.server_id;')" = "1"
test "$(mysql -Nse 'SELECT @@GLOBAL.gtid_mode;')" = "ON"

test "$(mysql -Nse "
SELECT COUNT(*)
FROM information_schema.schemata
WHERE schema_name = 'bet_odds';
")" = "0"

mysql -e "
CREATE DATABASE bet_odds
CHARACTER SET utf8mb3
COLLATE utf8mb3_general_ci;
"

mysql --protocol=socket -uroot \
    bet_odds < "$PROJECT/sql/bet-mysql84.sql"

mysql bet_odds -e "
SHOW FULL TABLES;

SELECT 'bookmaker' AS table_name, COUNT(*) AS row_count
FROM bookmaker
UNION ALL
SELECT 'competition', COUNT(*) FROM competition
UNION ALL
SELECT 'events_on_demand', COUNT(*) FROM events_on_demand
UNION ALL
SELECT 'market', COUNT(*) FROM market
UNION ALL
SELECT 'odds', COUNT(*) FROM odds
UNION ALL
SELECT 'outcome', COUNT(*) FROM outcome;
"

echo "[SUCCESS] Database imported"
