#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8

umask 077

START_TIME=$(date +%s)

WORK="/root/otus-mysql044-vm-test"
PROJECT="$WORK/project"
REMOTE="/root/otus-mysql044-project"

MASTER="mysql-test-master"
REPLICA="mysql-test-replica"

MASTER_IP="192.168.144.11"
REPLICA_IP="192.168.144.12"

MASTER_PORT=22441
REPLICA_PORT=22442

SNAPSHOT="mysql044-clean-os"

KEY="$WORK/private/lab-admin"
KNOWN="$WORK/private/known_hosts"

MODE="${1:-first}"

RUN="$WORK/test-results/run-$(date '+%Y%m%d-%H%M%S')"

install -d -m 700 "$RUN"

exec > >(tee "$RUN/integration.log") 2>&1

trap 'echo "[ERROR] Line $LINENO. Exit code: $?"; echo "Logs: $RUN"' ERR

SSH_OPTS=(
    -i "$KEY"
    -o IdentitiesOnly=yes
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile="$KNOWN"
    -o ConnectTimeout=5
)

vm() {

    local PORT="$1"
    shift

    ssh -n "${SSH_OPTS[@]}" \
        -p "$PORT" \
        ubuntu@127.0.0.1 "$@"

}

vm_input() {

    local PORT="$1"
    shift

    ssh "${SSH_OPTS[@]}" \
        -p "$PORT" \
        ubuntu@127.0.0.1 "$@"

}

vm_state() {

    VBoxManage showvminfo "$1" \
        --machinereadable |
        awk -F= '
            $1 == "VMState" {
                gsub(/"/, "", $2)
                print $2
            }
        '

}

wait_ssh() {

    local PORT="$1"
    local READY=0

    for ((ATTEMPT=1; ATTEMPT<=120; ATTEMPT++)); do

        if vm "$PORT" 'sudo -n true' \
            >/dev/null 2>&1; then

            READY=1
            break

        fi

        echo "[$ATTEMPT/120] Waiting for SSH on port $PORT"

        sleep 3

    done

    test "$READY" = "1"

}

wait_poweroff() {

    local NAME="$1"

    for ((ATTEMPT=1; ATTEMPT<=60; ATTEMPT++)); do

        if [[ "$(vm_state "$NAME")" = "poweroff" ]]; then

            echo "[OK] Powered off: $NAME"

            return 0

        fi

        sleep 2

    done

    echo "[ERROR] VM shutdown timeout: $NAME"

    return 1

}

check_clean_vm() {

    local PORT="$1"
    local NAME="$2"
    local ADDRESS="$3"

    vm "$PORT" "
        set -eu

        test \"\$(hostname -s)\" = '$NAME'

        . /etc/os-release

        test \"\$ID\" = 'ubuntu'
        test \"\$VERSION_ID\" = '26.04'

        ip -o -4 addr show |
            grep -F '$ADDRESS/24'

        ! command -v mysql

        ! ip -4 route get 192.168.88.233
        ! ip -4 route get 192.168.88.235

        sudo -n true

        echo '[OK] Clean and isolated test VM'
    "

}

run_stage() {

    local PORT="$1"
    local SCRIPT="$2"
    local LABEL="$3"

    local STAGE_START

    STAGE_START=$(date +%s)

    echo
    echo "============================================"
    echo "RUNNING: $LABEL"
    echo "Script: $SCRIPT"
    echo "Started: $(date '+%F %T %Z')"
    echo "============================================"

    vm "$PORT" \
        "sudo -n env DEBIAN_FRONTEND=noninteractive \
        bash '$REMOTE/scripts/$SCRIPT'" |
        tee "$RUN/$LABEL.log"

    grep -F '[SUCCESS]' "$RUN/$LABEL.log"

    printf '%s\tPASS\t%ss\n' \
        "$LABEL" \
        "$(($(date +%s) - STAGE_START))" \
        >> "$RUN/results.tsv"

    echo "[PASS] $LABEL"

}

test "$(id -u)" -eq 0
test "$(hostname -s)" = "otus-1"

case "$MODE" in
    first|repeat) ;;
    *) exit 1 ;;
esac

echo "========== 1/10 SAFETY AND BASELINE =========="

test "$(vm_state "$MASTER")" = "running"
test "$(vm_state "$REPLICA")" = "running"

check_clean_vm "$MASTER_PORT" "$MASTER" "$MASTER_IP"

check_clean_vm "$REPLICA_PORT" "$REPLICA" "$REPLICA_IP"

PHYSICAL_GTID_BEFORE="$(mysql -Nse \
    'SELECT @@GLOBAL.gtid_executed;')"

echo "Physical Master GTID: $PHYSICAL_GTID_BEFORE"

mysqladmin --protocol=socket -uroot ping

echo
echo "========== 2/10 CLEAN VM SNAPSHOTS =========="

if [[ "$MODE" = "first" ]]; then

    vm "$MASTER_PORT" \
        'sudo -n systemctl poweroff' || true

    vm "$REPLICA_PORT" \
        'sudo -n systemctl poweroff' || true

    wait_poweroff "$MASTER"
    wait_poweroff "$REPLICA"

    for NAME in "$MASTER" "$REPLICA"; do

        VBoxManage snapshot "$NAME" take "$SNAPSHOT" \
            --description="Clean Ubuntu 26.04.1 before MySQL installation"

        echo "[OK] Clean snapshot created: $NAME"

    done

    VBoxManage startvm "$MASTER" --type=headless
    VBoxManage startvm "$REPLICA" --type=headless

    wait_ssh "$MASTER_PORT"
    wait_ssh "$REPLICA_PORT"

fi

check_clean_vm "$MASTER_PORT" "$MASTER" "$MASTER_IP"

check_clean_vm "$REPLICA_PORT" "$REPLICA" "$REPLICA_IP"

echo
echo "========== 3/10 PROJECT TRANSFER =========="

(
    cd "$PROJECT"

    find scripts configs -type f -print0 |
        sort -z |
        xargs -0 sha256sum

    sha256sum \
        sql/bet.dmp \
        sql/bet-mysql84.sql

) > "$RUN/input.sha256"

cat "$RUN/input.sha256"

for PORT in "$MASTER_PORT" "$REPLICA_PORT"; do

    vm "$PORT" "
        sudo -n test ! -e '$REMOTE' &&
        sudo -n install -d -m 700 \
            '$REMOTE' \
            '$REMOTE/logs'
    "

    tar -C "$PROJECT" -cf - \
        scripts \
        configs \
        sql/bet.dmp \
        sql/bet-mysql84.sql \
        .gitignore |
        vm_input "$PORT" \
            "sudo -n tar -xf - -C '$REMOTE'"

    vm_input "$PORT" \
        "sudo -n bash -c 'cd \"$REMOTE\" && sha256sum -c -'" \
        < "$RUN/input.sha256"

    echo "[OK] Project transferred: SSH port $PORT"

done

echo
echo "========== 4/10 INTER-VM SSH AUTHENTICATION =========="

MASTER_PUBKEY="$(vm "$MASTER_PORT" '
    sudo -n bash -c "
        install -d -m 700 /root/.ssh
        test ! -e /root/.ssh/id_ed25519
        ssh-keygen -q -t ed25519 -N \"\" \
            -f /root/.ssh/id_ed25519
        cat /root/.ssh/id_ed25519.pub
    "
')"

[[ "$MASTER_PUBKEY" = ssh-ed25519* ]]

printf 'restrict,from="%s" %s\n' \
    "$MASTER_IP" \
    "$MASTER_PUBKEY" |
    vm_input "$REPLICA_PORT" '
        sudo -n install -d -m 700 /root/.ssh
        sudo -n tee /root/.ssh/authorized_keys >/dev/null
        sudo -n chmod 600 /root/.ssh/authorized_keys
    '

printf '%s\n' \
    'PermitRootLogin prohibit-password' \
    'PasswordAuthentication no' |
    vm_input "$REPLICA_PORT" '
        sudo -n tee \
            /etc/ssh/sshd_config.d/00-otus-mysql-test.conf \
            >/dev/null

        sudo -n sshd -t

        sudo -n systemctl reload ssh.service
    '

REPLICA_HOSTKEY="$(vm "$REPLICA_PORT" \
    'sudo -n cat /etc/ssh/ssh_host_ed25519_key.pub')"

[[ "$REPLICA_HOSTKEY" = ssh-ed25519* ]]

printf '%s %s\n' \
    "$REPLICA_IP" "$REPLICA_HOSTKEY" |
    vm_input "$MASTER_PORT" '
        sudo -n tee /root/.ssh/known_hosts >/dev/null
        sudo -n chmod 600 /root/.ssh/known_hosts
    '

test "$(vm "$MASTER_PORT" "
    sudo -n ssh -n \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=yes \
        root@$REPLICA_IP hostname -s
")" = "$REPLICA"

echo "[OK] Secure test Master-to-Replica SSH verified"

echo
echo "========== 5/10 INSTALL MYSQL =========="

run_stage \
    "$MASTER_PORT" \
    01-install-mysql.sh \
    01-master-install

run_stage \
    "$REPLICA_PORT" \
    01-install-mysql.sh \
    01-replica-install

MASTER_VERSION="$(vm "$MASTER_PORT" \
    "sudo -n mysql -Nse 'SELECT VERSION();'")"

REPLICA_VERSION="$(vm "$REPLICA_PORT" \
    "sudo -n mysql -Nse 'SELECT VERSION();'")"

echo "Master MySQL:  $MASTER_VERSION"
echo "Replica MySQL: $REPLICA_VERSION"

[[ "$MASTER_VERSION" = 8.4.* ]]

test "$MASTER_VERSION" = "$REPLICA_VERSION"

echo "[OK] Identical MySQL 8.4 versions installed"

echo
echo "========== 6/10 CONFIGURE MYSQL AND IMPORT =========="

run_stage \
    "$MASTER_PORT" \
    02-configure-master.sh \
    02-configure-master

run_stage \
    "$MASTER_PORT" \
    03-import-database.sh \
    03-import-database

run_stage \
    "$REPLICA_PORT" \
    04-configure-replica.sh \
    04-configure-replica

echo
echo "========== 7/10 INITIALIZE GTID REPLICATION =========="

run_stage \
    "$MASTER_PORT" \
    05-create-and-transfer-snapshot.sh \
    05-create-and-transfer-snapshot

run_stage \
    "$REPLICA_PORT" \
    06-start-replication.sh \
    06-start-replication

echo
echo "========== 8/10 REPLICATION AND MYSQL RESTART TESTS =========="

run_stage \
    "$MASTER_PORT" \
    08-test-replication.sh \
    08-test-replication

run_stage \
    "$MASTER_PORT" \
    09-test-restart.sh \
    09-test-restart

echo
echo "========== 9/10 FULL VM REBOOT TEST =========="

MASTER_BOOT_BEFORE="$(vm "$MASTER_PORT" \
    'cat /proc/sys/kernel/random/boot_id')"

REPLICA_BOOT_BEFORE="$(vm "$REPLICA_PORT" \
    'cat /proc/sys/kernel/random/boot_id')"

GTID_BEFORE="$(vm "$MASTER_PORT" \
    "sudo -n mysql -Nse 'SELECT @@GLOBAL.gtid_executed;'")"

echo "GTID before reboot: $GTID_BEFORE"

vm "$MASTER_PORT" \
    'sudo -n systemctl reboot' || true

vm "$REPLICA_PORT" \
    'sudo -n systemctl reboot' || true

wait_reboot() {

    local PORT="$1"
    local OLD_BOOT="$2"
    local NEW_BOOT

    for ((ATTEMPT=1; ATTEMPT<=120; ATTEMPT++)); do

        NEW_BOOT="$(vm "$PORT" \
            'cat /proc/sys/kernel/random/boot_id' \
            2>/dev/null || true)"

        if [[ -n "$NEW_BOOT" &&
              "$NEW_BOOT" != "$OLD_BOOT" ]]; then

            echo "[OK] New boot ID: $NEW_BOOT"

            vm "$PORT" '
                sudo -n systemctl is-active --quiet mysql.service
            ' 2>/dev/null && return 0

        fi

        echo "[$ATTEMPT/120] Waiting for VM reboot on port $PORT"

        sleep 3

    done

    return 1

}

wait_reboot "$MASTER_PORT" "$MASTER_BOOT_BEFORE"

wait_reboot "$REPLICA_PORT" "$REPLICA_BOOT_BEFORE"

GTID_AFTER="$(vm "$MASTER_PORT" \
    "sudo -n mysql -Nse 'SELECT @@GLOBAL.gtid_executed;'")"

test "$GTID_BEFORE" = "$GTID_AFTER"

[[ "$GTID_AFTER" =~ ^[a-fA-F0-9:,-]+$ ]]

WAIT_RESULT="$(vm "$REPLICA_PORT" \
    "sudo -n mysql -Nse \
    \"SELECT WAIT_FOR_EXECUTED_GTID_SET('$GTID_AFTER',60);\"")"

test "$WAIT_RESULT" = "0"

READY=0

for ((ATTEMPT=1; ATTEMPT<=60; ATTEMPT++)); do

    STATUS="$(vm "$REPLICA_PORT" \
        "sudo -n mysql -e 'SHOW REPLICA STATUS\G'")"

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

    sleep 2

done

test "$READY" = "1"

REPLICA_GTID="$(vm "$REPLICA_PORT" \
    "sudo -n mysql -Nse 'SELECT @@GLOBAL.gtid_executed;'")"

test "$GTID_AFTER" = "$REPLICA_GTID"

test "$(vm "$REPLICA_PORT" \
    "sudo -n mysql -Nse 'SELECT @@GLOBAL.super_read_only;'")" = "1"

CHECKSUM_SQL="CHECKSUM TABLE
    bet_odds.bookmaker,
    bet_odds.competition,
    bet_odds.market,
    bet_odds.odds,
    bet_odds.outcome
    EXTENDED;"

vm "$MASTER_PORT" \
    "sudo -n mysql -Nbe \"$CHECKSUM_SQL\"" \
    > "$RUN/master-after-vm-reboot.tsv"

vm "$REPLICA_PORT" \
    "sudo -n mysql -Nbe \"$CHECKSUM_SQL\"" \
    > "$RUN/replica-after-vm-reboot.tsv"

diff -u \
    "$RUN/master-after-vm-reboot.tsv" \
    "$RUN/replica-after-vm-reboot.tsv"

vm "$MASTER_PORT" \
    "sudo -n cat '$REMOTE/sql/master-after-tests.tsv'" \
    > "$RUN/master-before-vm-reboot.tsv"

diff -u \
    "$RUN/master-before-vm-reboot.tsv" \
    "$RUN/master-after-vm-reboot.tsv"

cat "$RUN/master-after-vm-reboot.tsv"

printf '%s\n' "$STATUS" \
    > "$RUN/replica-status-after-vm-reboot.txt"

for PORT in "$MASTER_PORT" "$REPLICA_PORT"; do

    vm "$PORT" '
        sudo -n systemctl is-enabled mysql.service
        sudo -n systemctl is-active mysql.service

        ! ip -4 route get 192.168.88.233
        ! ip -4 route get 192.168.88.235
    '

done

echo "[PASS] Full VM reboot"
echo "[PASS] Automatic GTID replication recovery"
echo "[PASS] Data checksums preserved"

printf '10-full-vm-reboot\tPASS\n' \
    >> "$RUN/results.tsv"

echo
echo "========== 10/10 COLLECT EVIDENCE AND VERIFY PHYSICAL LAB =========="

for ROLE in master replica; do

    if [[ "$ROLE" = "master" ]]; then

        PORT="$MASTER_PORT"

    else

        PORT="$REPLICA_PORT"

    fi

    install -d -m 700 "$RUN/artifacts/$ROLE"

    vm "$PORT" \
        "sudo -n tar -C '$REMOTE' -cf - logs sql" |
        tar -xf - -C "$RUN/artifacts/$ROLE"

    vm_input "$PORT" \
        "sudo -n bash -c 'cd \"$REMOTE\" && sha256sum -c -'" \
        < "$RUN/input.sha256"

    echo "[OK] Results collected: $ROLE"

done

systemctl is-active mysql.service

mysqladmin --protocol=socket -uroot ping

PHYSICAL_GTID_AFTER="$(mysql -Nse \
    'SELECT @@GLOBAL.gtid_executed;')"

test "$PHYSICAL_GTID_BEFORE" = "$PHYSICAL_GTID_AFTER"

ssh -n \
    -o BatchMode=yes \
    -o ConnectTimeout=10 \
    root@192.168.88.235 \
    "mysql -e 'SHOW REPLICA STATUS\G' |
    grep -E 'Replica_IO_Running:|Replica_SQL_Running:|Seconds_Behind_Source:|Last_IO_Errno:|Last_SQL_Errno:'"

echo
echo "--- Test results ---"

cat "$RUN/results.tsv"

echo
echo "--- Running virtual machines ---"

VBoxManage list runningvms

echo
echo "============================================"
echo "[SUCCESS] FULL MYSQL INTEGRATION TEST PASSED"
echo "============================================"
echo "Operating system: Ubuntu 26.04.1 LTS"
echo "MySQL: $MASTER_VERSION"
echo "Deployment scripts: PASSED"
echo "GTID replication: PASSED"
echo "TLS replication: PASSED"
echo "Data integrity: PASSED"
echo "Replication filters: PASSED"
echo "MySQL restart: PASSED"
echo "Full VM reboot: PASSED"
echo "Automatic recovery: PASSED"
echo "Script checksums: VERIFIED"
echo "Physical Master GTID: UNCHANGED"
echo "Clean VM snapshots: PRESERVED"
echo "Results: $RUN"
echo "Finished: $(date '+%F %T %Z')"
echo "Elapsed: $(($(date +%s) - START_TIME)) seconds"
echo "============================================"
