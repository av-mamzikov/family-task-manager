#!/usr/bin/env bash
set -euo pipefail

archive=${1:?Укажите путь к ftm-linux-x64.tar.gz}
fixture="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
work=$(mktemp -d)
network="ftm-artifact-${RANDOM}-$$"
postgres="$network-db"
telegram="$network-telegram"
host="$network-host"
recovery="$network-restore"

cleanup() {
    if [[ $1 != 0 ]]; then
        docker logs "$host" 2>&1 || true
        docker logs "$telegram" 2>&1 || true
    fi
    docker rm --force --volumes "$host" "$telegram" "$postgres" "$recovery" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf -- "$work"
}
trap 'cleanup $?' EXIT

mkdir -- "$work/app" "$work/fixture"
tar -xzf "$archive" -C "$work/app"
chmod -R a+rX "$work/app"
cp -- "$fixture/telegram-fixture.py" "$fixture/exercise-telegram.py" "$work/fixture/"
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj '/CN=api.telegram.org' \
    -addext 'subjectAltName=DNS:api.telegram.org' \
    -keyout "$work/fixture/key.pem" -out "$work/fixture/cert.pem" 2>"$work/openssl.log" || {
        cat "$work/openssl.log" >&2
        exit 1
    }
chmod a+r "$work/fixture/cert.pem"

# Внешняя сеть недоступна всем контейнерам. DNS-имя Telegram ведёт на локальный стенд.
docker network create --internal "$network" >/dev/null
docker run -d --name "$postgres" --network "$network" --network-alias postgres \
    -e POSTGRES_PASSWORD=fixture-admin-password postgres:16-alpine >/dev/null
docker run -d --name "$telegram" --network "$network" --network-alias api.telegram.org \
    --mount "type=bind,source=$work/fixture,target=/fixture,readonly" \
    python:3.13-alpine python /fixture/telegram-fixture.py >/dev/null

pg() {
    local server=$1
    shift
    docker exec -i "$server" psql -X -v ON_ERROR_STOP=1 -At -U postgres "$@"
}

wait_for_postgres() {
    local server=$1
    for _ in {1..30}; do
        if docker exec "$server" pg_isready -h 127.0.0.1 -U postgres -q; then return; fi
        sleep 1
    done
    return 1
}

wait_for_postgres "$postgres"
pg "$postgres" -d postgres <<'SQL'
CREATE ROLE ftm_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD 'fixture-app-password';
CREATE DATABASE ftm_prod OWNER ftm_app;
REVOKE ALL ON DATABASE ftm_prod FROM PUBLIC;
SQL

docker run -d --name "$host" --network "$network" --network-alias ftm-host --user app \
    --mount "type=bind,source=$work/app,target=/app,readonly" \
    --mount "type=bind,source=$work/fixture/cert.pem,target=/telegram-cert.pem,readonly" \
    --workdir /app \
    -e ASPNETCORE_ENVIRONMENT=Production -e ASPNETCORE_URLS=http://0.0.0.0:8080 \
    -e SSL_CERT_FILE=/telegram-cert.pem -e Logging__FilePath=/tmp/family-task-manager-.log \
    -e Bot__BotToken=123456789:ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghi \
    -e 'ConnectionStrings__DefaultConnection=Host=postgres;Database=ftm_prod;Username=ftm_app;Password=fixture-app-password' \
    mcr.microsoft.com/dotnet/aspnet:10.0-noble dotnet FamilyTaskManager.Host.dll >/dev/null

wait_until_ready() {
    local since=${1:-0}
    for _ in {1..45}; do
        if docker exec "$telegram" python -c \
            'from urllib.request import urlopen; urlopen("http://ftm-host:8080/health", timeout=2).close()' \
            2>/dev/null && docker logs --since "$since" "$host" 2>&1 | grep -F 'Bot Module started: @CiFixtureBot' >/dev/null &&
            docker logs --since "$since" "$host" 2>&1 | grep -E 'Scheduler [^ ]+ started\.' >/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

wait_until_ready
history_sql='SELECT "MigrationId", "ProductVersion" FROM "__EFMigrationsHistory" ORDER BY "MigrationId"'
schedule_sql='SELECT trigger_name, cron_expression, time_zone_id FROM qrtz_cron_triggers ORDER BY trigger_name'
tables_sql="SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND left(tablename, 5) = 'qrtz_'"
family_task_counts='SELECT (SELECT count(*) FROM "Families"), (SELECT count(*) FROM "TaskInstances")'
fixture_task_sql=$(cat <<'SQL'
SELECT t."Title"
FROM "TaskInstances" t JOIN "Families" f ON f."Id" = t."FamilyId"
JOIN "FamilyMembers" m ON m."Id" = t."AssignedToMemberId"
JOIN "Users" u ON u."Id" = m."UserId"
WHERE f."Name" = 'Стендовая семья' AND u."TelegramId" = 900001 AND t."Status" = 'InProgress'
SQL
)

local_dump() {
    local file=$1
    docker exec "$postgres" pg_dump -Fc -U postgres -d ftm_prod >"$work/$file"
    (cd "$work" && sha256sum "$file" >>SHA256SUMS)
}

history=$(pg "$postgres" -d ftm_prod -c "$history_sql")
schedule=$(pg "$postgres" -d ftm_prod -c "$schedule_sql")
[[ -n $history ]]
[[ $schedule == *'TaskReminderJob-trigger|10 */15 * * * ?|'* ]]
[[ $(pg "$postgres" -d ftm_prod -c "$tables_sql") == 11 ]]
[[ $(pg "$postgres" -d ftm_prod -c "$family_task_counts") == '0|0' ]]
local_dump empty.dump

docker exec "$telegram" python /fixture/exercise-telegram.py
task_title=$(pg "$postgres" -d ftm_prod -c "$fixture_task_sql")
[[ -n $task_title ]]

# Сохраняем cron-выражение и оставляем запас до следующего планового запуска.
pg "$postgres" -d ftm_prod <<'SQL'
BEGIN;
CREATE TEMP TABLE fixture_clock AS
SELECT CASE WHEN scheduled > accelerated + interval '30 seconds'
       THEN accelerated ELSE scheduled END AS fire_at
FROM (
    SELECT to_timestamp((next_fire_time - 621355968000000000) / 10000000.0) AS scheduled,
           clock_timestamp() + interval '35 seconds' AS accelerated
    FROM qrtz_triggers WHERE trigger_name = 'TaskReminderJob-trigger'
) AS candidate;
UPDATE "TaskInstances" SET "DueAt" = (SELECT fire_at + interval '20 seconds' FROM fixture_clock)
WHERE "AssignedToMemberId" IS NOT NULL;
UPDATE qrtz_triggers
SET next_fire_time = (SELECT 621355968000000000 + extract(epoch FROM fire_at) * 10000000 FROM fixture_clock)
WHERE trigger_name = 'TaskReminderJob-trigger' AND trigger_state = 'WAITING'
AND next_fire_time > 621355968000000000 + extract(epoch FROM clock_timestamp() + interval '30 seconds') * 10000000;
COMMIT;
SQL
docker exec "$telegram" python /fixture/exercise-telegram.py "$task_title"

restarted_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker restart "$host" >/dev/null
wait_until_ready "$restarted_at"
[[ $(pg "$postgres" -d ftm_prod -c "$fixture_task_sql") == "$task_title" ]]
[[ $(pg "$postgres" -d ftm_prod -c "$schedule_sql") == "$schedule" ]]
docker exec "$host" sh -c 'grep -Fq "Bot Module started: @CiFixtureBot" /tmp/family-task-manager-*.log'
docker stop "$host" >/dev/null
fixture_counts=$(pg "$postgres" -d ftm_prod -c "$family_task_counts")
[[ $fixture_counts == '1|'* ]]
local_dump fixture.dump
docker stop "$postgres" >/dev/null

(cd "$work" && sha256sum --check SHA256SUMS)

# Обе БД восстанавливаются с локальных файлов при остановленном источнике и без сети.
docker run -d --name "$recovery" --network none \
    -e POSTGRES_PASSWORD=fixture-recovery-password postgres:16-alpine >/dev/null
wait_for_postgres "$recovery"
pg "$recovery" -d postgres <<'SQL'
CREATE ROLE ftm_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE;
CREATE DATABASE ftm_restored_empty OWNER ftm_app;
CREATE DATABASE ftm_restored_fixture OWNER ftm_app;
SQL

for snapshot in empty fixture; do
    target="ftm_restored_$snapshot"
    docker exec -i "$recovery" pg_restore -U postgres --role=ftm_app --dbname="$target" \
        --no-owner --no-acl --single-transaction --exit-on-error <"$work/$snapshot.dump"
    [[ $(pg "$recovery" -d "$target" -c "$history_sql") == "$history" ]]
    [[ $(pg "$recovery" -d "$target" -c "$schedule_sql") == "$schedule" ]]
    [[ $(pg "$recovery" -d "$target" -c "$tables_sql") == 11 ]]
done
[[ $(pg "$recovery" -d ftm_restored_empty -c "$family_task_counts") == '0|0' ]]
[[ $(pg "$recovery" -d ftm_restored_fixture -c "$family_task_counts") == "$fixture_counts" ]]
[[ $(pg "$recovery" -d ftm_restored_fixture -c "$fixture_task_sql") == "$task_title" ]]
echo 'Linux артефакт прошёл сценарий Telegram с напоминанием и восстановление пустой и заполненной PG16 без сети.'
