#!/bin/bash
set -euo pipefail
if [[ ! -e /.dockerenv || "$EUID" != 0 || ! -e /fixture/input.tar.gz ]]; then
    echo "Проверка рассчитана на одноразовый стенд Ubuntu без внешней сети" >&2
    exit 1
fi

cd /workspace
artifact=/fixture/input.tar.gz
socket_port=18917
stage=/usr/local/lib/family-task-manager
admin="$stage/ftm-admin"
state=/var/lib/family-task-manager
first=1000000000000000000000000000000000000000
second=2000000000000000000000000000000000000000
bad=3000000000000000000000000000000000000000

expect_failure() {
    if "$@"; then
        echo "Ожидался отказ: $*" >&2
        exit 1
    fi
}

inventory_play() { ansible-playbook -i /fixture/inventory.yml "deploy/ansible/$1.yml" "${@:2}"; }
pg() { runuser -u postgres -- psql -XAt -v ON_ERROR_STOP=1 -d "$@"; }
snapshot() { find /var/backups/family-task-manager -mindepth 1 -maxdepth 1 -name 'ftm-prod-*' | sort | tail -1; }
digest() { sha256sum "$1" | cut -d' ' -f1; }
send() {
    ssh -F /dev/null -i /fixture/deploy-key -o StrictHostKeyChecking=yes \
      -o UserKnownHostsFile=/fixture/known_hosts ftm-release@127.0.0.1 "deploy $2 $3" < "$1"
}
release() {
    local file=$1 sha=$2 sha256=$3
    FTM_HOST=127.0.0.1 FTM_IDENTITY=/fixture/deploy-key FTM_KNOWN_HOSTS=/fixture/known_hosts \
      FTM_ARTIFACT="$file" FTM_SHA="$sha" FTM_DIGEST="$sha256" \
      ansible-playbook -i localhost, deploy/ansible/release.yml
}
neighbor_pids() {
    systemctl show ftm-test-neighbor@18501.service ftm-test-neighbor@18502.service -p MainPID --value
}
verify_neighbors() {
    [[ "$(neighbor_pids)" == "$(cat /fixture/neighbor-pids)" ]]
    curl -fsS http://127.0.0.1:18501/ >/dev/null
    curl -fsS http://127.0.0.1:18502/ >/dev/null
    systemctl is-active --quiet ftm-test-neighbor.timer
    [[ "$(pg neighbor_db -c 'SELECT id FROM neighbor;')" == 17 ]]
}

prepare() {
    install -d /usr/local/lib/transcript
    install -m 755 deploy/tests/fixtures/host-lock /usr/local/lib/transcript/host-lock
    printf '\n127.0.0.1 api.telegram.org %s\n' "$(hostname)" >> /etc/hosts
    openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj '/CN=api.telegram.org' \
      -addext 'subjectAltName=DNS:api.telegram.org' -keyout /fixture/key.pem \
      -out /fixture/cert.pem >/dev/null 2>&1
    cp /fixture/cert.pem /usr/local/share/ca-certificates/ftm-fixture.crt
    update-ca-certificates >/dev/null
    cat >/etc/systemd/system/ftm-test-telegram.service <<'UNIT'
[Service]
ExecStart=/usr/bin/python3 /workspace/tests/deployment/telegram-fixture.py
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/ftm-test-neighbor@.service <<'UNIT'
[Service]
ExecStart=/usr/bin/python3 -m http.server %i --bind 127.0.0.1
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/ftm-test-neighbor.timer <<'UNIT'
[Timer]
OnCalendar=daily
Unit=ftm-test-neighbor@18501.service
[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
    systemctl enable --now ftm-test-telegram.service ftm-test-neighbor@18501.service \
      ftm-test-neighbor@18502.service ftm-test-neighbor.timer
    systemctl start postgresql@16-main.service ssh.service
    for pass in {1..20}; do
        if curl -fsS http://127.0.0.1:18501/ >/dev/null 2>&1 && \
           curl -fsS http://127.0.0.1:18502/ >/dev/null 2>&1 && \
           curl -fsS https://api.telegram.org/getMe >/dev/null 2>&1; then break; fi
        sleep 1
    done
    neighbor_pids >/fixture/neighbor-pids
    ssh-keygen -q -N '' -t ed25519 -f /fixture/deploy-key
    ssh-keygen -q -N '' -t ed25519 -f /fixture/backup-key
    printf '127.0.0.1 %s\n' "$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)" >/fixture/known_hosts
    cat >/fixture/inventory.yml <<YAML
all:
  children:
    family_task_manager:
      hosts:
        localhost:
          ansible_connection: local
          ansible_python_interpreter: /usr/bin/python3
      vars:
        ftm_http_port: $socket_port
        ftm_neighbor_units: [ftm-test-neighbor@18501.service, ftm-test-neighbor@18502.service]
        ftm_neighbor_urls: [http://127.0.0.1:18501/, http://127.0.0.1:18502/]
        ftm_neighbor_timers: [ftm-test-neighbor.timer]
        ftm_neighbor_metrics_command: [/usr/bin/curl, -fsS, 'http://127.0.0.1:18501/']
        ftm_neighbor_private_paths: [/fixture/neighbor-private]
        ftm_release_public_key: $(cat /fixture/deploy-key.pub)
        ftm_backup_public_key: $(cat /fixture/backup-key.pub)
        ftm_pg_password: fixture-postgres-password-00000000
        ftm_telegram_token: 123456789:ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghi
        ftm_telegram_username: CiFixtureBot
        ftm_chat_url: https://t.me/ci_fixture
    family_task_manager_restore:
      hosts:
        localhost:
          ansible_connection: local
          ansible_python_interpreter: /usr/bin/python3
YAML
    install -d -m 700 /fixture/neighbor-private
    pg postgres -c 'CREATE DATABASE neighbor_db;'
    pg neighbor_db -c 'CREATE TABLE neighbor (id int); INSERT INTO neighbor VALUES (17);'
}

exercise() {
    prepare
    systemctl start "ftm-test-neighbor@$socket_port.service"
    expect_failure inventory_play provision
    [[ ! -e "$state" && -z "$(pg postgres -c "SELECT oid FROM pg_database WHERE datname = 'ftm_prod';")" ]]
    systemctl stop "ftm-test-neighbor@$socket_port.service"
    inventory_play provision
    inventory_play provision
    inventory_play backup
    verify_neighbors
    [[ ! -e /opt/family-task-manager/current ]]
    local sha256
    sha256="$(digest "$artifact")"
    "$admin" admit "$first" "$sha256"
    expect_failure release "$artifact" "$second" "$sha256"
    release "$artifact" "$first" "$sha256"
    release "$artifact" "$first" "$sha256"
    systemctl start family-task-manager-backup.service
    [[ "$(pg ftm_prod -c 'SELECT count(*) FROM "Families";')" == 0 ]]
    [[ "$(pg ftm_prod -c "SELECT count(*) FROM pg_tables WHERE tablename LIKE 'qrtz_%';")" == 11 ]]
    pg ftm_prod <<'SQL'
INSERT INTO "Families" ("Id", "Name", "CreatedAt")
VALUES ('00000000-0000-4000-8000-000000000017', 'Systemd fixture', now());
SQL
    "$admin" admit "$second" "$sha256"
    PGAPPNAME=ftm-release-fixture-blocker pg ftm_prod -c \
      'BEGIN; LOCK TABLE "Families" IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(60);' &
    local blocker_pid=$!
    for pass in {1..100}; do
        if [[ "$(pg postgres -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'ftm-release-fixture-blocker' AND wait_event = 'PgSleep';")" == 1 ]]; then break; fi
        sleep 0.1
    done
    [[ $pass -lt 100 ]]
    send "$artifact" "$second" "$sha256" &
    local interrupted=$!
    for pass in {1..100}; do
        if [[ -e "$state/release-before-start" ]] &&
            find /var/backups/family-task-manager -name '.incomplete-*' -print -quit | grep -q .; then break; fi
        sleep 0.2
    done
    [[ $pass -lt 100 ]]
    systemctl kill --signal=KILL --kill-whom=main family-task-manager-release.service
    pg postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'ftm-release-fixture-blocker';"
    wait "$blocker_pid" || true
    expect_failure wait "$interrupted"
    [[ "$(readlink /opt/family-task-manager/current)" == "releases/$first" ]]
    [[ ! -e "$state/release-before-start" && ! -e /etc/family-task-manager/blocked ]]
    systemctl is-active --quiet family-task-manager.service

    ssh -F /dev/null -i /fixture/deploy-key -o StrictHostKeyChecking=yes \
      -o UserKnownHostsFile=/fixture/known_hosts ftm-release@127.0.0.1 "deploy $second $sha256" \
      < "$artifact" >/fixture/disconnected-ssh.log 2>&1 &
    local ssh_pid=$!
    for pass in {1..200}; do
        if systemctl is-active --quiet family-task-manager-release.service; then
            kill -KILL "$ssh_pid" 2>/dev/null || true
            break
        fi
        sleep 0.1
    done
    [[ $pass -lt 200 ]]
    wait "$ssh_pid" || true
    for pass in {1..100}; do
        if [[ "$(readlink /opt/family-task-manager/current)" == "releases/$second" ]] &&
            ! systemctl is-active --quiet family-task-manager-release.service; then break; fi
        sleep 0.2
    done
    [[ "$(readlink /opt/family-task-manager/current)" == "releases/$second" && ! -e /etc/family-task-manager/blocked ]]
    [[ "$(pg ftm_prod -c 'SELECT "Name" FROM "Families";')" == 'Systemd fixture' ]]
    verify_neighbors
    mkdir /fixture/bad
    tar -xzf "$artifact" -C /fixture/bad
    printf '{"Kestrel":{"Endpoints":{"Collision":{"Url":"http://127.0.0.1:18501"}}}}\n' \
      >/fixture/bad/appsettings.Production.json
    tar -czf /fixture/bad.tar.gz -C /fixture/bad .
    "$admin" admit "$bad" "$(digest /fixture/bad.tar.gz)"
    expect_failure release /fixture/bad.tar.gz "$bad" "$(digest /fixture/bad.tar.gz)"
    [[ -e /etc/family-task-manager/blocked && -e "$state/release-transaction.json" ]]
    expect_failure systemctl is-active --quiet family-task-manager.service
    expect_failure "$admin" admit "$second" "$sha256"
    expect_failure systemctl start family-task-manager-backup.service
    verify_neighbors
}

recover_and_remove() {
    systemctl is-active --quiet postgresql@16-main.service
    expect_failure systemctl is-active --quiet family-task-manager.service
    systemctl start family-task-manager.service || true
    expect_failure systemctl is-active --quiet family-task-manager.service
    neighbor_pids >/fixture/neighbor-pids
    "$admin" recover "$second" "SCHEMA COMPATIBLE $second"
    curl -fsS "http://127.0.0.1:$socket_port/health" >/dev/null
    [[ "$(pg ftm_prod -c 'SELECT "Name" FROM "Families";')" == 'Systemd fixture' ]]
    systemctl start family-task-manager-backup.service
    local copy folder host
    copy="$(snapshot)"
    pg_createcluster --port 55432 --start 16 ftmrestore >/dev/null
    folder="/fixture/$(basename "$copy")"
    cp -a "$copy" "$folder"
    inventory_play restore -e "ftm_restore_snapshot=$folder ftm_restore_database=ftm_restore_systemd ftm_restore_role=ftm_restore_systemd ftm_restore_pg_port=55432"
    [[ "$(runuser -u postgres -- psql -p 55432 -XAtd ftm_restore_systemd -c 'SELECT "Name" FROM "Families";')" == 'Systemd fixture' ]]
    "$admin" deny
    touch /opt/family-task-manager/unknown
    expect_failure inventory_play uninstall
    rm /opt/family-task-manager/unknown
    inventory_play uninstall
    inventory_play uninstall
    [[ "$(pg ftm_prod -c 'SELECT "Name" FROM "Families";')" == 'Systemd fixture' ]]
    [[ "$(pg postgres -c "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'ftm_app';")" == f ]]
    test -f "$copy/database.dump"
    verify_neighbors
    host="$(python3 -c 'import json; print(json.load(open("/var/lib/family-task-manager/installation.json"))["hostname"])')"
    expect_failure inventory_play uninstall -e ftm_purge_database='wrong host'
    expect_failure inventory_play uninstall -e "{\"ftm_purge_database\":\"DELETE $host 16/main ftm_prod\"}"
    inventory_play uninstall -e "{\"ftm_purge_database\":\"DELETE $host 16/main ftm_prod\",\"ftm_verified_snapshot\":\"$(basename "$copy")\"}"
    [[ -z "$(pg postgres -c "SELECT oid FROM pg_database WHERE datname = 'ftm_prod';")" ]]
    test -f "$copy/database.dump"
    inventory_play uninstall -e "{\"ftm_purge_archives\":\"DELETE $host /var/backups/family-task-manager\"}"
    [[ ! -e /var/backups/family-task-manager ]]
    test -f "$folder/database.dump"
    verify_neighbors
}

case "${1:-}" in
    exercise) exercise ;;
    recover) recover_and_remove ;;
    *) exit 2 ;;
esac
