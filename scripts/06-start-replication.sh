#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export MYSQL_HISTFILE=/dev/null

umask 077

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SECRET_DIR="/root/.otus-mysql-secrets"

MYSQL=(mysql --protocol=socket -uroot)

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-replica"

test "$("${MYSQL[@]}" -Nse 'SELECT @@GLOBAL.server_id;')" = "2"

test -z "$("${MYSQL[@]}" -Nse 'SELECT @@GLOBAL.gtid_executed;')"

test -z "$("${MYSQL[@]}" -e 'SHOW REPLICA STATUS\G')"

test "$("${MYSQL[@]}" -Nse "
SELECT COUNT(*)
FROM information_schema.schemata
WHERE schema_name = 'bet_odds';
")" = "0"

(
    cd "$PROJECT/sql"
    sha256sum -c bet-odds-replica-seed.sha256
)

PASSWORD="$(cat "$SECRET_DIR/replication-password")"

[[ "$PASSWORD" =~ ^[a-f0-9]{32}$ ]]

install -o root -g mysql -m 644 \
    "$SECRET_DIR/master-ca.pem" \
    /etc/mysql/otus-master-ca.pem

restore_protection() {
    "${MYSQL[@]}" -e "
    SET GLOBAL read_only = ON;
    SET GLOBAL super_read_only = ON;
    "
}

trap restore_protection EXIT

"${MYSQL[@]}" -e "
SET GLOBAL super_read_only = OFF;
SET GLOBAL read_only = OFF;

SET SESSION sql_log_bin = 0;

CREATE DATABASE bet_odds
CHARACTER SET utf8mb3
COLLATE utf8mb3_general_ci;
"

"${MYSQL[@]}" \
    --init-command="SET SESSION sql_log_bin=0" \
    bet_odds \
    < "$PROJECT/sql/bet-odds-replica-seed.sql"

EXPECTED_GTID="$(cat "$PROJECT/sql/master-snapshot-gtid.txt")"

test "$("${MYSQL[@]}" -Nse 'SELECT @@GLOBAL.gtid_executed;')" = "$EXPECTED_GTID"

"${MYSQL[@]}" -Nse "
SELECT 'bookmaker', COUNT(*) FROM bet_odds.bookmaker
UNION ALL
SELECT 'competition', COUNT(*) FROM bet_odds.competition
UNION ALL
SELECT 'market', COUNT(*) FROM bet_odds.market
UNION ALL
SELECT 'odds', COUNT(*) FROM bet_odds.odds
UNION ALL
SELECT 'outcome', COUNT(*) FROM bet_odds.outcome;
" > "$PROJECT/sql/replica-initial-row-counts.tsv"

diff -u \
    "$PROJECT/sql/master-snapshot-row-counts.tsv" \
    "$PROJECT/sql/replica-initial-row-counts.tsv"

restore_protection

printf '%s\n' \
    "CHANGE REPLICATION SOURCE TO" \
    "SOURCE_HOST='192.168.144.11'," \
    "SOURCE_PORT=3306," \
    "SOURCE_USER='repl'," \
    "SOURCE_PASSWORD='$PASSWORD'," \
    "SOURCE_AUTO_POSITION=1," \
    "SOURCE_SSL=1," \
    "SOURCE_SSL_CA='/etc/mysql/otus-master-ca.pem'," \
    "SOURCE_SSL_VERIFY_SERVER_CERT=0," \
    "SOURCE_TLS_VERSION='TLSv1.2,TLSv1.3'," \
    "SOURCE_CONNECT_RETRY=5," \
    "SOURCE_RETRY_COUNT=10;" |
    "${MYSQL[@]}"

unset PASSWORD

"${MYSQL[@]}" -e 'START REPLICA;'

READY=0

for ((ATTEMPT=1; ATTEMPT<=60; ATTEMPT++)); do

    STATUS="$("${MYSQL[@]}" -e 'SHOW REPLICA STATUS\G')"

    IO="$(awk '$1=="Replica_IO_Running:" {print $2}' <<< "$STATUS")"

    SQL="$(awk '$1=="Replica_SQL_Running:" {print $2}' <<< "$STATUS")"

    LAG="$(awk '$1=="Seconds_Behind_Source:" {print $2}' <<< "$STATUS")"

    IO_ERR="$(awk '$1=="Last_IO_Errno:" {print $2}' <<< "$STATUS")"

    SQL_ERR="$(awk '$1=="Last_SQL_Errno:" {print $2}' <<< "$STATUS")"

    echo "[$ATTEMPT/60] IO=$IO SQL=$SQL LAG=$LAG IO_ERR=$IO_ERR SQL_ERR=$SQL_ERR"

    if [[ "$IO" = "Yes" &&
          "$SQL" = "Yes" &&
          "$LAG" = "0" &&
          "$IO_ERR" = "0" &&
          "$SQL_ERR" = "0" ]]; then

        READY=1
        break

    fi

    sleep 1

done

printf '%s\n' "$STATUS"

test "$READY" = "1"

echo "[SUCCESS] GTID replication started"
