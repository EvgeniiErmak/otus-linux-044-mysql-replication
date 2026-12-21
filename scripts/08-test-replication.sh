#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export MYSQL_HISTFILE=/dev/null

umask 077

START_TIME=$(date +%s)

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DATABASE="bet_odds"
REPLICA="root@192.168.144.12"

TEST_ID=-440044
TEST_NAME="OTUS_REPLICATION_TEST_044"
UPDATED_NAME="OTUS_REPLICATION_UPDATED_044"

MYSQL=(mysql --protocol=socket -uroot)

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-master"

LOG="$PROJECT/logs/mysql-test-master-08-replication-tests-fixed.log"

exec > >(tee "$LOG") 2>&1

trap 'echo "[ERROR] Line $LINENO. Exit code: $?"' ERR

BOOKMAKER_CREATED=0
EXCLUDED_CREATED=0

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

    gtid="$(master_sql \
        'SELECT @@GLOBAL.gtid_executed;')"

    [[ "$gtid" =~ ^[a-fA-F0-9:,-]+$ ]]

    echo "Target GTID: $gtid"

    result="$(replica_sql "
        SELECT WAIT_FOR_EXECUTED_GTID_SET(
            '$gtid',
            30
        );
    ")"

    if [[ "$result" != "0" ]]; then
        echo "[ERROR] GTID synchronization failed"
        replica_status
        return 1
    fi

    echo "[OK] GTID transaction processed"
}

check_replication() {
    STATUS="$(replica_status)"

    test -n "$STATUS"

    assert_equal \
        "$(status_field Replica_IO_Running)" \
        "Yes" \
        "Replica IO thread"

    assert_equal \
        "$(status_field Replica_SQL_Running)" \
        "Yes" \
        "Replica SQL thread"

    assert_equal \
        "$(status_field Last_IO_Errno)" \
        "0" \
        "Replica IO errors"

    assert_equal \
        "$(status_field Last_SQL_Errno)" \
        "0" \
        "Replica SQL errors"

    assert_equal \
        "$(status_field Auto_Position)" \
        "1" \
        "GTID auto-positioning"

    assert_equal \
        "$(status_field Source_SSL_Allowed)" \
        "Yes" \
        "Replication TLS enabled"
}

cleanup() {
    local rc=$?

    trap - EXIT

    if (( rc != 0 )); then

        echo "[WARNING] Test interrupted"

        if (( BOOKMAKER_CREATED == 1 )); then
            master_sql "
                DELETE FROM bookmaker
                WHERE id = $TEST_ID
                AND bookmaker_name IN (
                    '$TEST_NAME',
                    '$UPDATED_NAME'
                );
            " || true
        fi

        if (( EXCLUDED_CREATED == 1 )); then
            master_sql "
                DELETE FROM events_on_demand
                WHERE id = $TEST_ID
                AND sortname = '$TEST_NAME';
            " || true
        fi

        if (( BOOKMAKER_CREATED == 1 ||
              EXCLUDED_CREATED == 1 )); then
            wait_replication || true
        fi

        echo "[INFO] Test data cleanup attempted"

    fi

    exit "$rc"
}

trap cleanup EXIT

echo "========== 1/12 SYSTEM CHECK =========="

systemctl is-active mysql.service

mysqladmin --protocol=socket -uroot ping

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.server_id;')" \
    "1" "Master server ID"

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.gtid_mode;')" \
    "ON" "Master GTID"

assert_equal \
    "$(master_sql 'SELECT @@GLOBAL.binlog_format;')" \
    "ROW" "Master binlog format"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.server_id;')" \
    "2" "Replica server ID"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.super_read_only;')" \
    "1" "Replica write protection"

echo
echo "========== 2/12 REPLICATION PRECHECK =========="

STATUS="$(replica_status)"

printf '%s\n' "$STATUS"

check_replication

wait_replication

echo "[OK] Replication is operational"

echo
echo "========== 3/12 TEST IDENTIFIER CHECK =========="

master_sql 'SHOW CREATE TABLE bookmaker;'

master_sql 'SHOW CREATE TABLE events_on_demand;'

assert_equal \
    "$(master_sql "
        SELECT COUNT(*)
        FROM bookmaker
        WHERE id = $TEST_ID
        OR bookmaker_name IN (
            '$TEST_NAME',
            '$UPDATED_NAME'
        );
    ")" \
    "0" "Master test identifier available"

assert_equal \
    "$(master_sql "
        SELECT COUNT(*)
        FROM events_on_demand
        WHERE id = $TEST_ID;
    ")" \
    "0" "Excluded table test identifier available"

assert_equal \
    "$(replica_sql "
        SELECT COUNT(*)
        FROM bet_odds.bookmaker
        WHERE id = $TEST_ID
        OR bookmaker_name IN (
            '$TEST_NAME',
            '$UPDATED_NAME'
        );
    ")" \
    "0" "Replica test identifier available"

echo
echo "========== 4/12 INITIAL DATA CHECKSUMS =========="

CHECKSUM_SQL="CHECKSUM TABLE
    bet_odds.bookmaker,
    bet_odds.competition,
    bet_odds.market,
    bet_odds.odds,
    bet_odds.outcome
    EXTENDED;"

MASTER_BEFORE="$PROJECT/sql/master-before-tests.tsv"
REPLICA_BEFORE="$PROJECT/sql/replica-before-tests.tsv"

master_sql "$CHECKSUM_SQL" > "$MASTER_BEFORE"

replica_sql "$CHECKSUM_SQL" > "$REPLICA_BEFORE"

cat "$MASTER_BEFORE"

test "$(wc -l < "$MASTER_BEFORE")" = "5"

if grep -qw NULL "$MASTER_BEFORE"; then
    echo "[ERROR] Invalid checksum"
    exit 1
fi

diff -u "$MASTER_BEFORE" "$REPLICA_BEFORE"

EXCLUDED_CHECKSUM_BEFORE="$(master_sql "
    CHECKSUM TABLE bet_odds.events_on_demand EXTENDED;
")"

AUTO_INCREMENT_SQL="
SELECT TABLE_NAME, AUTO_INCREMENT
FROM information_schema.tables
WHERE TABLE_SCHEMA = '$DATABASE'
AND TABLE_NAME IN (
    'bookmaker',
    'events_on_demand'
)
ORDER BY TABLE_NAME;
"

AUTO_INCREMENT_BEFORE="$(master_sql "$AUTO_INCREMENT_SQL")"

echo "--- Initial AUTO_INCREMENT ---"

printf '%s\n' "$AUTO_INCREMENT_BEFORE"

echo "[OK] Initial table checksums match"

echo
echo "========== 5/12 INSERT REPLICATION TEST =========="

master_sql "
INSERT INTO bookmaker (
    id,
    bookmaker_name
)
VALUES (
    $TEST_ID,
    '$TEST_NAME'
);
"

BOOKMAKER_CREATED=1

echo "--- Master ---"

master_sql "
SELECT id, bookmaker_name
FROM bookmaker
WHERE id = $TEST_ID;
"

wait_replication

echo "--- Replica ---"

replica_sql "
SELECT id, bookmaker_name
FROM bet_odds.bookmaker
WHERE id = $TEST_ID;
"

assert_equal \
    "$(replica_sql "
        SELECT COUNT(*)
        FROM bet_odds.bookmaker
        WHERE id = $TEST_ID
        AND bookmaker_name = '$TEST_NAME';
    ")" \
    "1" "INSERT replicated"

echo "[PASS] INSERT successfully replicated"

echo
echo "========== 6/12 UPDATE REPLICATION TEST =========="

master_sql "
UPDATE bookmaker
SET bookmaker_name = '$UPDATED_NAME'
WHERE id = $TEST_ID
AND bookmaker_name = '$TEST_NAME';
"

echo "--- Master ---"

master_sql "
SELECT id, bookmaker_name
FROM bookmaker
WHERE id = $TEST_ID;
"

wait_replication

echo "--- Replica ---"

replica_sql "
SELECT id, bookmaker_name
FROM bet_odds.bookmaker
WHERE id = $TEST_ID;
"

assert_equal \
    "$(replica_sql "
        SELECT COUNT(*)
        FROM bet_odds.bookmaker
        WHERE id = $TEST_ID
        AND bookmaker_name = '$UPDATED_NAME';
    ")" \
    "1" "UPDATE replicated"

echo "[PASS] UPDATE successfully replicated"

echo
echo "========== 7/12 DELETE REPLICATION TEST =========="

master_sql "
DELETE FROM bookmaker
WHERE id = $TEST_ID
AND bookmaker_name = '$UPDATED_NAME';
"

wait_replication

assert_equal \
    "$(master_sql "
        SELECT COUNT(*)
        FROM bookmaker
        WHERE id = $TEST_ID;
    ")" \
    "0" "Master test record removed"

assert_equal \
    "$(replica_sql "
        SELECT COUNT(*)
        FROM bet_odds.bookmaker
        WHERE id = $TEST_ID;
    ")" \
    "0" "Replica test record removed"

BOOKMAKER_CREATED=0

echo "[PASS] DELETE successfully replicated"

echo
echo "========== 8/12 EXCLUDED TABLE TEST =========="

master_sql "
INSERT INTO events_on_demand (
    id,
    sortname
)
VALUES (
    $TEST_ID,
    '$TEST_NAME'
);
"

EXCLUDED_CREATED=1

echo "--- Master excluded table ---"

master_sql "
SELECT id, sortname
FROM events_on_demand
WHERE id = $TEST_ID;
"

assert_equal \
    "$(master_sql "
        SELECT COUNT(*)
        FROM events_on_demand
        WHERE id = $TEST_ID
        AND sortname = '$TEST_NAME';
    ")" \
    "1" "Excluded test record created on Master"

wait_replication

assert_equal \
    "$(replica_sql "
        SELECT COUNT(*)
        FROM information_schema.tables
        WHERE TABLE_SCHEMA = '$DATABASE'
        AND TABLE_NAME IN (
            'events_on_demand',
            'v_same_event'
        );
    ")" \
    "0" "Excluded objects absent on Replica"

check_replication

echo "[PASS] Excluded table was not replicated"

master_sql "
DELETE FROM events_on_demand
WHERE id = $TEST_ID
AND sortname = '$TEST_NAME';
"

wait_replication

assert_equal \
    "$(master_sql "
        SELECT COUNT(*)
        FROM events_on_demand
        WHERE id = $TEST_ID;
    ")" \
    "0" "Excluded test record removed"

EXCLUDED_CREATED=0

echo
echo "========== 9/12 REPLICA WRITE PROTECTION =========="

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.read_only;')" \
    "1" "Read Only enabled"

assert_equal \
    "$(replica_sql 'SELECT @@GLOBAL.super_read_only;')" \
    "1" "Super Read Only enabled"

if WRITE_RESULT="$(replica_sql "
    UPDATE bet_odds.bookmaker
    SET bookmaker_name = bookmaker_name
    WHERE id = $TEST_ID;
" 2>&1)"; then

    echo "[ERROR] Replica accepted direct write"
    exit 1

else

    printf '%s\n' "$WRITE_RESULT"

    grep -q 'ERROR 1290' <<< "$WRITE_RESULT"

fi

echo "[PASS] Direct write to Replica rejected"

echo
echo "========== 10/12 FINAL DATA INTEGRITY =========="

MASTER_AFTER="$PROJECT/sql/master-after-tests.tsv"
REPLICA_AFTER="$PROJECT/sql/replica-after-tests.tsv"

master_sql "$CHECKSUM_SQL" > "$MASTER_AFTER"

replica_sql "$CHECKSUM_SQL" > "$REPLICA_AFTER"

diff -u "$MASTER_BEFORE" "$MASTER_AFTER"

diff -u "$REPLICA_BEFORE" "$REPLICA_AFTER"

diff -u "$MASTER_AFTER" "$REPLICA_AFTER"

EXCLUDED_CHECKSUM_AFTER="$(master_sql "
    CHECKSUM TABLE bet_odds.events_on_demand EXTENDED;
")"

assert_equal \
    "$EXCLUDED_CHECKSUM_AFTER" \
    "$EXCLUDED_CHECKSUM_BEFORE" \
    "Excluded table checksum preserved"

AUTO_INCREMENT_AFTER="$(master_sql "$AUTO_INCREMENT_SQL")"

assert_equal \
    "$AUTO_INCREMENT_AFTER" \
    "$AUTO_INCREMENT_BEFORE" \
    "AUTO_INCREMENT values preserved"

echo "--- Final checksums ---"

cat "$MASTER_AFTER"

echo "[PASS] All replicated table checksums match"
echo "[PASS] Original data preserved"

echo
echo "========== 11/12 FINAL GTID AND TLS STATUS =========="

wait_replication

MASTER_GTID="$(master_sql \
    'SELECT @@GLOBAL.gtid_executed;')"

REPLICA_GTID="$(replica_sql \
    'SELECT @@GLOBAL.gtid_executed;')"

echo "Master GTID:  $MASTER_GTID"
echo "Replica GTID: $REPLICA_GTID"

assert_equal \
    "$(master_sql "
        SELECT GTID_SUBTRACT(
            '$MASTER_GTID',
            '$REPLICA_GTID'
        );
    ")" \
    "" "No missing GTID transactions"

assert_equal \
    "$(master_sql "
        SELECT GTID_SUBTRACT(
            '$REPLICA_GTID',
            '$MASTER_GTID'
        );
    ")" \
    "" "No unexpected Replica GTID transactions"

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

echo "[PASS] Actual replication TLS verified"
echo "[PASS] GTID sets match"

echo
echo "========== 12/12 FINAL REPLICATION STATUS =========="

wait_replication

READY=0

for ((ATTEMPT=1; ATTEMPT<=15; ATTEMPT++)); do

    check_replication

    LAG="$(status_field Seconds_Behind_Source)"

    echo "[$ATTEMPT/15] Replication lag: $LAG"

    if [[ "$LAG" = "0" ]]; then
        READY=1
        break
    fi

    sleep 1

done

test "$READY" = "1"

printf '%s\n' "$STATUS"

printf '%s\n' "$STATUS" \
    > "$PROJECT/logs/mysql-test-replica-replica-status-after-tests.txt"

echo "--- Master tables ---"

master_sql 'SHOW FULL TABLES;'

echo "--- Replica tables ---"

replica_sql 'SHOW FULL TABLES FROM bet_odds;'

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
    > "$PROJECT/sql/master-after-tests-counts.tsv"

replica_sql "$COUNTS_SQL" \
    > "$PROJECT/sql/replica-after-tests-counts.tsv"

diff -u \
    "$PROJECT/sql/master-after-tests-counts.tsv" \
    "$PROJECT/sql/replica-after-tests-counts.tsv"

diff -u \
    "$PROJECT/sql/master-snapshot-row-counts.tsv" \
    "$PROJECT/sql/master-after-tests-counts.tsv"

cat "$PROJECT/sql/master-after-tests-counts.tsv"

TOTAL_ROWS="$(
    awk -F '\t' \
        '{n += $2} END {print n+0}' \
        "$PROJECT/sql/master-after-tests-counts.tsv"
)"

test "$TOTAL_ROWS" = "706"

echo
echo "============================================"
echo "[SUCCESS] ALL REPLICATION TESTS PASSED"
echo "============================================"
echo "Master: 192.168.144.11"
echo "Replica: 192.168.144.12"
echo "Database: $DATABASE"
echo "INSERT replication: PASSED"
echo "UPDATE replication: PASSED"
echo "DELETE replication: PASSED"
echo "Table filtering: PASSED"
echo "Replica write protection: PASSED"
echo "Table checksums: MATCH"
echo "Original data: PRESERVED"
echo "Original rows: $TOTAL_ROWS"
echo "AUTO_INCREMENT values: PRESERVED"
echo "Test records: REMOVED"
echo "GTID consistency: VERIFIED"
echo "GTID: $MASTER_GTID"
echo "Replication TLS version: $TLS_VERSION"
echo "Replication TLS cipher: $TLS_CIPHER"
echo "Replication lag: 0 seconds"
echo "Replication errors: NONE"
echo "Script: $PROJECT/scripts/08-test-replication.sh"
echo "Log: $LOG"
echo "Finished: $(date '+%F %T %Z')"
echo "Elapsed: $(($(date +%s) - START_TIME)) seconds"
echo "============================================"

