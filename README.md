# OTUS Linux Professional — 044 — MySQL: Backup + Репликация

Автор: Евгений Ермак.

## Задание

Развернуть базу данных bet_odds на Master и настроить GTID-репликацию пяти таблиц на Replica.

## Окружение

- Ubuntu Server 26.04.1 LTS.
- MySQL 8.4.13.
- GTID Auto Position, Binary Log ROW.
- TLS 1.3.
- Replica: read_only и super_read_only.

Физический стенд: otus-1 (192.168.88.233) и otus-2 (192.168.88.235).

Независимые испытания установочных скриптов проведены на двух виртуальных машинах VirtualBox с cloud-init:

| Роль | Имя | IP | Server ID |
|---|---|---|---|
| Master | mysql-test-master | 192.168.144.11 | 1 |
| Replica | mysql-test-replica | 192.168.144.12 | 2 |

## Таблицы

| Таблица | Строк |
|---|---:|
| bookmaker | 4 |
| competition | 335 |
| market | 7 |
| odds | 345 |
| outcome | 15 |
| Всего | 706 |

Таблица events_on_demand и представление v_same_event не реплицируются.

## Содержимое репозитория

- [scripts](scripts/) — проверенные скрипты установки и тестирования.
- [configs](configs/) — конфигурация Master и Replica.
- [sql](sql/) — исходный дамп и версия для MySQL 8.4.
- [lab](lab/) — сценарий интеграционного тестирования.
- [logs/run-1](logs/run-1/) — первый полный прогон.
- [logs/run-2](logs/run-2/) — второй полный прогон.
- [logs/physical](logs/physical/) — результаты физического стенда.
- [SHA256SUMS.tested](SHA256SUMS.tested) — контрольные суммы испытанных файлов.

## Развёртывание

Подготовить два чистых сервера Ubuntu 26.04 с именами и IP-адресами из таблицы тестового стенда. Использовать отдельную сеть.

Клонировать репозиторий на оба сервера под root в одинаковый каталог:

    git clone https://github.com/EvgeniiErmak/otus-linux-044-mysql-replication.git /root/otus-mysql044-project
    cd /root/otus-mysql044-project
    sha256sum -c SHA256SUMS.tested

Настроить SSH-доступ root с Master на Replica по отдельному ключу. Проверить подлинность SSH host key реплики и разрешить вход только по ключу.

Выполнить команды строго по порядку:

| Порядок | Сервер | Команда |
|---|---|---|
| 1 | Master и Replica | `bash scripts/01-install-mysql.sh` |
| 2 | Master | `bash scripts/02-configure-master.sh` |
| 3 | Master | `bash scripts/03-import-database.sh` |
| 4 | Replica | `bash scripts/04-configure-replica.sh` |
| 5 | Master | `bash scripts/05-create-and-transfer-snapshot.sh` |
| 6 | Replica | `bash scripts/06-start-replication.sh` |
| 7 | Master | `bash scripts/08-test-replication.sh` |
| 8 | Master | `bash scripts/09-test-restart.sh` |

Скрипты предназначены для первоначального развёртывания на чистых серверах, а не для повторной установки поверх рабочей базы данных.

Пароль репликации создаётся автоматически и хранится вне репозитория. TLS использует CA источника, но проверка соответствия имени сервера сертификату отключена. Конфигурация предназначена для учебного изолированного стенда.

## Проверка

На обоих серверах:

    mysql -e "SHOW TABLES FROM bet_odds;"
    mysql -e "SELECT @@GLOBAL.gtid_executed;"

На Replica:

    mysql -e 'SHOW REPLICA STATUS\G'

Ожидаемые значения:

- Replica_IO_Running: Yes
- Replica_SQL_Running: Yes
- Seconds_Behind_Source: 0
- Last_IO_Errno: 0
- Last_SQL_Errno: 0
- Auto_Position: 1

## Результаты испытаний

21 декабря 2026 года выполнены два независимых развёртывания из чистых снимков Ubuntu.

- Первый прогон: 281 секунда.
- Второй прогон: 171 секунда.
- 20 из 20 этапов: PASS.
- INSERT, UPDATE, DELETE: успешно.
- Фильтрация таблиц: успешно.
- Защита Replica от прямой записи: успешно.
- Перезапуск MySQL и полная перезагрузка ВМ: успешно.
- GTID-наборы синхронизированы.
- Контрольные суммы таблиц совпали.
- UUID MySQL при второй установке отличается от первого.
- Действующие физические серверы сохранены.

Доказательства: [первый прогон](logs/run-1/integration.log), [второй прогон](logs/run-2/integration.log), [физический стенд](logs/physical/final-status.txt).

Сценарий lab/run-tests.sh сохранён как использованный при испытаниях инструмент. Он рассчитан на конкретный локальный стенд otus-1 с двумя предварительно созданными ВМ, а не является универсальным установщиком VirtualBox. Для независимого развёртывания используются приведённые выше проверенные скрипты на двух подготовленных Ubuntu-серверах.
