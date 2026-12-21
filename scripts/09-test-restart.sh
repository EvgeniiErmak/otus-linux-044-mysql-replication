#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export MYSQL_HISTFILE=/dev/null

umask 077

START_TIME=$(date +%s)

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DATABASE="bet_odds"

MASTER_IP="192.168.144.11"
REPLICA_IP="192.168.144.12"


REPLICA="root@$REPLICA_IP"

MYSQL=(mysql --protocol=socket -uroot)

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-master"
MASTER_UUID="$(mysql --protocol=socket -uroot -Nse 'SELECT @@GLOBAL.server_uuid;')"
test -n "$MASTER_UUID"

LOG="$PROJECT/logs/mysql-test-master-09-restart-test.log"

exec > >(tee "$LOG") 2>&1

trap 'echo "[ERROR] Line $LINENO. Exit code: $?"' ERR

master_sql() {
    "${MYSQL[@]}" \
        --batch \
        --skip-column-names \
        "$DATABASE" \
        -e "$1" </dev/null
}

replica_sql() {
    local command

    printf -v command '%q ' \
        mysql \
        --protocol=socket \
        -uroot \
        --batch \
        --skip-column-names \
        -e "$1"

    ssh -n \
        -o ConnectTimeout=10 \
        "$REPLICA" "$command"
}

replica_status() {
    ssh -n \
        -o ConnectTimeout=10 \
        "$REPLICA" \
        "mysql --protocol=socket -uroot -e 'SHOW REPLICA STATUS\G'"
}

status_field() {
    printf '%s\n' "$STATUS" |
        awk -v key="$1:" '$1 == key {print $2}'
}

assert_equal() {
    local actual="$1"
    local expected="$2"
    local description="$3"

    if [[ "$actual" != "$expected" ]]; then
        echo "[ERROR] $description"
        echo "Expected: <$expected>"
        echo "Actual:   <$actual>"
        return 1
    fi

    echo "[OK] $description"
}

wait_replication() {
    local gtid
    local result
    local stable=0
    local started
    local elapsed

    started="$(date +%s)"

    gtid="$(master_sql \
        'SELECT @@GLOBAL.gtid_executed;')"

    [[ "$gtid" =~ ^[a-fA-F0-9:,-]+$ ]]

    echo "Target GTID: $gtid"

    for ((attempt=1; attempt<=120; attempt++)); do

        elapsed=$(($(date +%s) - started))

        if (( elapsed >= 120 )); then
            break
        fi

        if STATUS="$(replica_status 2>/dev/null)"; then

            IO="$(status_field Replica_IO_Running)"
            SQL="$(status_field Replica_SQL_Running)"
            LAG="$(status_field Seconds_Behind_Source)"
            IO_ERR="$(status_field Last_IO_Errno)"
            SQL_ERR="$(status_field Last_SQL_Errno)"

            printf '[%03d/120] IO=%s SQL=%s LAG=%s IO_ERR=%s SQL_ERR=%s Elapsed=%ss\n' \
                "$attempt" "$IO" "$SQL" "$LAG" \
                "$IO_ERR" "$SQL_ERR" "$elapsed"

            if [[ "$IO" = "Yes" &&
                  "$SQL" = "Yes" &&
                  "$LAG" = "0" &&
                  "$IO_ERR" = "0" &&
                  "$SQL_ERR" = "0" ]]; then

                if result="$(replica_sql "
                    SELECT WAIT_FOR_EXECUTED_GTID_SET(
                        '$gtid',
                        1
                    );
                ")"; then

                    if [[ "$result" = "0" ]]; then
                        stable=$((stable + 1))
                    else
                        stable=0
                    fi

                else
                    stable=0
                fi

            else
                stable=0
            fi

            if (( stable >= 3 )); then
                echo "[OK] Replication recovered automatically"
                echo "[OK] Three consecutive healthy checks"
                return 0
            fi

        else

            stable=0

            printf '[%03d/120] Replica unavailable; elapsed=%ss\n' \
                "$attempt" "$elapsed"

        fi

        sleep 1

    done

    echo "[ERROR] Automatic replication recovery failed"

    replica_status || true

    return 1
}

echo "========== 1/10 SYSTEM PRECHECK =========="

systemctl is-active mysql.service

systemctl is-enabled mysql.service

mysqladmin --protocol=socket -uroot ping

ssh -n \
    -o ConnectTimeout=10 \
    "$REPLICA" '
    set -eu

    test "$(hostname -s)" = "mysql-test-replica"

    systemctl is-active mysql.service

    systemctl is-enabled mysql.service

    mysqladmin --protocol=socket -uroot ping
'

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.server_id;')" \
    "1" "Master server ID"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.server_id;')" \
    "2" "Replica server ID"

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.gtid_mode;')" \
    "ON" "Master GTID"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.gtid_mode;')" \
    "ON" "Replica GTID"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.super_read_only;')" \
    "1" "Replica write protection"

wait_replication

echo
echo "========== 2/10 SAVE INITIAL STATE =========="

INITIAL_GTID="$(master_sql \
    'SELECT @@GLOBAL.gtid_executed;')"

INITIAL_REPLICA_GTID="$(replica_sql \
    'SELECT @@GLOBAL.gtid_executed;')"

assert_equal \
    "$INITIAL_GTID" \
    "$INITIAL_REPLICA_GTID" \
    "Initial GTID consistency"

echo "Initial GTID: $INITIAL_GTID"

MASTER_PID_BEFORE="$(systemctl show \
    mysql.service -p MainPID --value)"

REPLICA_PID_BEFORE="$(
    ssh -n \
        -o ConnectTimeout=10 \
        "$REPLICA" \
        'systemctl show mysql.service -p MainPID --value'
)"

echo "Master PID before:  $MASTER_PID_BEFORE"
echo "Replica PID before: $REPLICA_PID_BEFORE"

CHECKSUM_SQL="CHECKSUM TABLE
    bet_odds.bookmaker,
    bet_odds.competition,
    bet_odds.market,
    bet_odds.odds,
    bet_odds.outcome
    EXTENDED;"

MASTER_BEFORE="$PROJECT/sql/master-before-restart.tsv"
REPLICA_BEFORE="$PROJECT/sql/replica-before-restart.tsv"

master_sql "$CHECKSUM_SQL" > "$MASTER_BEFORE"

replica_sql "$CHECKSUM_SQL" > "$REPLICA_BEFORE"

test "$(wc -l < "$MASTER_BEFORE")" = "5"

if grep -qw NULL "$MASTER_BEFORE"; then
    echo "[ERROR] Invalid initial checksum"
    exit 1
fi

diff -u "$MASTER_BEFORE" "$REPLICA_BEFORE"

diff -u \
    "$PROJECT/sql/master-after-tests.tsv" \
    "$MASTER_BEFORE"

cat "$MASTER_BEFORE"

echo "[OK] Initial data integrity verified"

echo
echo "========== 3/10 RESTART MASTER MYSQL =========="

echo "Restarting MySQL on mysql-test-master..."

systemctl restart mysql.service

systemctl is-active mysql.service

mysqladmin --protocol=socket -uroot ping

MASTER_PID_AFTER="$(systemctl show \
    mysql.service -p MainPID --value)"

test "$MASTER_PID_AFTER" != "0"
test "$MASTER_PID_AFTER" != "$MASTER_PID_BEFORE"

echo "Master PID before: $MASTER_PID_BEFORE"
echo "Master PID after:  $MASTER_PID_AFTER"

echo "[PASS] Master MySQL restarted"

echo
echo "========== 4/10 RECOVERY AFTER MASTER RESTART =========="

wait_replication

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.server_uuid;')" \
    "$MASTER_UUID" \
    "Master UUID preserved"

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.gtid_executed;')" \
    "$INITIAL_GTID" \
    "Master GTID preserved"

echo "[PASS] Replication recovered after Master restart"

echo
echo "========== 5/10 RESTART REPLICA MYSQL =========="

echo "Restarting MySQL on mysql-test-replica..."

ssh -n \
    -o ConnectTimeout=10 \
    "$REPLICA" '
    set -eu

    test "$(hostname -s)" = "mysql-test-replica"

    systemctl restart mysql.service

    systemctl is-active mysql.service

    mysqladmin --protocol=socket -uroot ping
'

REPLICA_PID_AFTER="$(
    ssh -n \
        -o ConnectTimeout=10 \
        "$REPLICA" \
        'systemctl show mysql.service -p MainPID --value'
)"

test "$REPLICA_PID_AFTER" != "0"
test "$REPLICA_PID_AFTER" != "$REPLICA_PID_BEFORE"

echo "Replica PID before: $REPLICA_PID_BEFORE"
echo "Replica PID after:  $REPLICA_PID_AFTER"

echo "[PASS] Replica MySQL restarted"

echo
echo "========== 6/10 REPLICA AUTOSTART =========="

wait_replication

echo "[PASS] Replica IO thread started automatically"
echo "[PASS] Replica SQL thread started automatically"
echo "[PASS] No manual START REPLICA required"

echo
echo "========== 7/10 GTID AND CONFIGURATION =========="

MASTER_GTID="$(master_sql \
    'SELECT @@GLOBAL.gtid_executed;')"

REPLICA_GTID="$(replica_sql \
    'SELECT @@GLOBAL.gtid_executed;')"

echo "Initial GTID: $INITIAL_GTID"
echo "Master GTID:  $MASTER_GTID"
echo "Replica GTID: $REPLICA_GTID"

assert_equal \
    "$MASTER_GTID" \
    "$INITIAL_GTID" \
    "Master GTID unchanged"

assert_equal \
    "$REPLICA_GTID" \
    "$MASTER_GTID" \
    "Replica GTID matches Master"

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.gtid_mode;')" \
    "ON" "Master GTID enabled"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.gtid_mode;')" \
    "ON" "Replica GTID enabled"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.read_only;')" \
    "1" "Replica Read Only preserved"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.super_read_only;')" \
    "1" "Replica Super Read Only preserved"

EXPECTED_FILTERS="$(printf '%s\n' \
    bet_odds.bookmaker \
    bet_odds.competition \
    bet_odds.market \
    bet_odds.odds \
    bet_odds.outcome | sort)"

ACTUAL_FILTERS="$(replica_sql "
SELECT FILTER_RULE
FROM performance_schema.replication_applier_global_filters
WHERE FILTER_NAME = 'REPLICATE_DO_TABLE';
" | tr ',' '\n' |
    sed 's/^[[:space:]]*//;s/[[:space:]]*$//' |
    sort)"

assert_equal \
    "$ACTUAL_FILTERS" \
    "$EXPECTED_FILTERS" \
    "All five replication filters preserved"

printf '%s\n' "$ACTUAL_FILTERS"

echo
echo "========== 8/10 DATA INTEGRITY AFTER RESTART =========="

MASTER_AFTER="$PROJECT/sql/master-after-restart.tsv"
REPLICA_AFTER="$PROJECT/sql/replica-after-restart.tsv"

master_sql "$CHECKSUM_SQL" > "$MASTER_AFTER"

replica_sql "$CHECKSUM_SQL" > "$REPLICA_AFTER"

diff -u "$MASTER_BEFORE" "$MASTER_AFTER"

diff -u "$REPLICA_BEFORE" "$REPLICA_AFTER"

diff -u "$MASTER_AFTER" "$REPLICA_AFTER"

echo "--- Final checksums ---"

cat "$MASTER_AFTER"

EXPECTED_TABLES="$(printf '%s\n' \
    bookmaker \
    competition \
    market \
    odds \
    outcome)"

ACTUAL_TABLES="$(replica_sql "
SELECT TABLE_NAME
FROM information_schema.tables
WHERE TABLE_SCHEMA = '$DATABASE'
ORDER BY TABLE_NAME;
")"

assert_equal \
    "$ACTUAL_TABLES" \
    "$EXPECTED_TABLES" \
    "Exactly five tables on Replica"

COUNTS_SQL="
SELECT 'bookmaker', COUNT(*) FROM bet_odds.bookmaker
UNION ALL
SELECT 'competition', COUNT(*) FROM bet_odds.competition
UNION ALL
SELECT 'market', COUNT(*) FROM bet_odds.market
UNION ALL
SELECT 'odds', COUNT(*) FROM bet_odds.odds
UNION ALL
SELECT 'outcome', COUNT(*) FROM bet_odds.outcome;
"

master_sql "$COUNTS_SQL" \
    > "$PROJECT/sql/master-after-restart-counts.tsv"

replica_sql "$COUNTS_SQL" \
    > "$PROJECT/sql/replica-after-restart-counts.tsv"

diff -u \
    "$PROJECT/sql/master-after-restart-counts.tsv" \
    "$PROJECT/sql/replica-after-restart-counts.tsv"

diff -u \
    "$PROJECT/sql/master-snapshot-row-counts.tsv" \
    "$PROJECT/sql/master-after-restart-counts.tsv"

cat "$PROJECT/sql/master-after-restart-counts.tsv"

TOTAL_ROWS="$(
    awk -F '\t' \
        '{n += $2} END {print n+0}' \
        "$PROJECT/sql/replica-after-restart-counts.tsv"
)"

assert_equal \
    "$TOTAL_ROWS" \
    "706" "All original replicated rows preserved"

echo "[PASS] Data integrity after restart verified"

echo
echo "========== 9/10 TLS VERIFICATION =========="

TLS_STATUS="$(master_sql "
SELECT s.VARIABLE_NAME, s.VARIABLE_VALUE
FROM performance_schema.threads AS t
JOIN performance_schema.status_by_thread AS s
    ON t.THREAD_ID = s.THREAD_ID
WHERE t.PROCESSLIST_USER = 'repl'
AND t.PROCESSLIST_COMMAND LIKE 'Binlog Dump%'
AND s.VARIABLE_NAME IN (
    'Ssl_cipher',
    'Ssl_version'
);
")"

printf '%s\n' "$TLS_STATUS"

TLS_CIPHER="$(
    printf '%s\n' "$TLS_STATUS" |
    awk -F '\t' '$1=="Ssl_cipher" {print $2}'
)"

TLS_VERSION="$(
    printf '%s\n' "$TLS_STATUS" |
    awk -F '\t' '$1=="Ssl_version" {print $2}'
)"

test -n "$TLS_CIPHER"
test -n "$TLS_VERSION"

echo "[PASS] TLS encryption recovered automatically"

echo
echo "========== 10/10 FINAL ACCEPTANCE =========="

STATUS="$(replica_status)"

printf '%s\n' "$STATUS"

printf '%s\n' "$STATUS" \
    > "$PROJECT/logs/mysql-test-replica-replica-status-after-restart.txt"

assert_equal \
    "$(status_field Source_Host)" \
    "$MASTER_IP" "Correct replication source"

assert_equal \
    "$(status_field Source_UUID)" \
    "$MASTER_UUID" "Correct source UUID"

assert_equal \
    "$(status_field Replica_IO_Running)" \
    "Yes" "Replica IO thread"

assert_equal \
    "$(status_field Replica_SQL_Running)" \
    "Yes" "Replica SQL thread"

assert_equal \
    "$(status_field Last_IO_Errno)" \
    "0" "No IO errors"

assert_equal \
    "$(status_field Last_SQL_Errno)" \
    "0" "No SQL errors"

assert_equal \
    "$(status_field Seconds_Behind_Source)" \
    "0" "Zero replication lag"

assert_equal \
    "$(status_field Auto_Position)" \
    "1" "GTID auto-positioning"

assert_equal \
    "$(status_field Source_SSL_Allowed)" \
    "Yes" "TLS enabled"

test "$(systemctl is-active mysql.service)" = "active"

test "$(systemctl is-enabled mysql.service)" = "enabled"

ssh -n \
    -o ConnectTimeout=10 \
    "$REPLICA" '
    set -eu

    test "$(systemctl is-active mysql.service)" = "active"

    test "$(systemctl is-enabled mysql.service)" = "enabled"
'

echo "--- Master service status ---"

systemctl show mysql.service \
    -p ActiveState \
    -p SubState \
    -p MainPID \
    -p ActiveEnterTimestamp \
    -p UnitFileState

echo "--- Replica service status ---"

ssh -n \
    -o ConnectTimeout=10 \
    "$REPLICA" '
    systemctl show mysql.service \
        -p ActiveState \
        -p SubState \
        -p MainPID \
        -p ActiveEnterTimestamp \
        -p UnitFileState
'

echo
echo "============================================"
echo "[SUCCESS] MYSQL RESTART TEST PASSED"
echo "============================================"
echo "Master: $MASTER_IP"
echo "Replica: $REPLICA_IP"
echo "Master restart: PASSED"
echo "Replica restart: PASSED"
echo "Automatic replication recovery: PASSED"
echo "Manual START REPLICA: NOT REQUIRED"
echo "GTID consistency: VERIFIED"
echo "GTID: $MASTER_GTID"
echo "Replication filters: PRESERVED"
echo "Original rows: $TOTAL_ROWS"
echo "Table checksums: MATCH"
echo "Original data: PRESERVED"
echo "Read Only: ON"
echo "Super Read Only: ON"
echo "TLS version: $TLS_VERSION"
echo "TLS cipher: $TLS_CIPHER"
echo "Replication lag: 0 seconds"
echo "Replication errors: NONE"
echo "Master service: ACTIVE"
echo "Replica service: ACTIVE"
echo "MySQL autostart: ENABLED ON BOTH SERVERS"
echo "Script: $PROJECT/scripts/09-test-restart.sh"
echo "Log: $LOG"
echo "Finished: $(date '+%F %T %Z')"
echo "Elapsed: $(($(date +%s) - START_TIME)) seconds"
echo "============================================"

