#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8

umask 077

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

REPLICA="root@192.168.144.12"
SECRET="/root/.otus-mysql-secrets/replication-password"
SEED="$PROJECT/sql/bet-odds-replica-seed.sql"

test "$(id -u)" -eq 0
test "$(hostname -s)" = "mysql-test-master"

test "$(mysql -Nse 'SELECT @@GLOBAL.server_id;')" = "1"
test "$(mysql -Nse 'SELECT @@GLOBAL.gtid_mode;')" = "ON"

grep -Eq '^[a-f0-9]{32}$' "$SECRET"

BEFORE="$(mysql -Nse 'SELECT @@GLOBAL.gtid_executed;')"

mysqldump \
    --protocol=socket \
    -uroot \
    --single-transaction \
    --set-gtid-purged=ON \
    --no-tablespaces \
    --skip-add-locks \
    --skip-lock-tables \
    --hex-blob \
    --quick \
    --skip-triggers \
    bet_odds \
    bookmaker competition market odds outcome \
    > "$SEED"

AFTER="$(mysql -Nse 'SELECT @@GLOBAL.gtid_executed;')"

test "$BEFORE" = "$AFTER"

printf '%s\n' "$AFTER" \
    > "$PROJECT/sql/master-snapshot-gtid.txt"

mysql -Nse "
SELECT 'bookmaker', COUNT(*) FROM bet_odds.bookmaker
UNION ALL
SELECT 'competition', COUNT(*) FROM bet_odds.competition
UNION ALL
SELECT 'market', COUNT(*) FROM bet_odds.market
UNION ALL
SELECT 'odds', COUNT(*) FROM bet_odds.odds
UNION ALL
SELECT 'outcome', COUNT(*) FROM bet_odds.outcome;
" > "$PROJECT/sql/master-snapshot-row-counts.tsv"

test "$(mysql -Nse 'SELECT @@GLOBAL.gtid_executed;')" = "$AFTER"

(
    cd "$PROJECT/sql"

    sha256sum \
        bet-odds-replica-seed.sql \
        master-snapshot-gtid.txt \
        master-snapshot-row-counts.tsv \
        > bet-odds-replica-seed.sha256
)

ssh -n -o ConnectTimeout=10 "$REPLICA" "
    set -eu
    test \"\$(hostname -s)\" = 'mysql-test-replica'
    install -d -m 700 /root/.otus-mysql-secrets
    install -d -m 700 '$PROJECT/sql'
"

scp -o ConnectTimeout=10 \
    "$SEED" \
    "$PROJECT/sql/master-snapshot-gtid.txt" \
    "$PROJECT/sql/master-snapshot-row-counts.tsv" \
    "$PROJECT/sql/bet-odds-replica-seed.sha256" \
    "$REPLICA:$PROJECT/sql/" </dev/null

scp -o ConnectTimeout=10 \
    "$SECRET" \
    "$REPLICA:/root/.otus-mysql-secrets/replication-password" \
    </dev/null

scp -o ConnectTimeout=10 \
    /var/lib/mysql/ca.pem \
    "$REPLICA:/root/.otus-mysql-secrets/master-ca.pem" \
    </dev/null

ssh -n -o ConnectTimeout=10 "$REPLICA" "
    set -eu
    chmod 600 /root/.otus-mysql-secrets/*
    cd '$PROJECT/sql'
    sha256sum -c bet-odds-replica-seed.sha256
"

echo "[SUCCESS] Snapshot created and transferred"
