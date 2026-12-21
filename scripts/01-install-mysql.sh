#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8

test "$(id -u)" -eq 0
case "$(hostname -s)" in
    mysql-test-master)
        ip -o -4 addr show | grep -F '192.168.144.11/'
        ;;
    mysql-test-replica)
        ip -o -4 addr show | grep -F '192.168.144.12/'
        ;;
    *)
        echo "[ERROR] Unexpected installation target"
        exit 1
        ;;
esac


apt-get update

apt-get install -y \
    mysql-server \
    mysql-client \
    openssl \
    openssh-client \
    python3

systemctl enable --now mysql.service

mysqladmin --protocol=socket -uroot ping

mysql --protocol=socket -uroot -e "
SELECT VERSION();
SELECT @@GLOBAL.server_uuid;
"

echo "[SUCCESS] MySQL installed"
