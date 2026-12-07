#!/usr/bin/env bash
set -euo pipefail

if [[ ! -e /.dockerenv || "$EUID" != 0 || -e /var/lib/family-task-manager || -e /opt/family-task-manager ]]; then
    echo "Проверка рассчитана на одноразовый контейнер Ubuntu с PostgreSQL 16" >&2
    exit 1
fi

source_dir="$(cd "$(dirname "$0")/../backup" && pwd)"
archive="/var/backups/family-task-manager"
pg_ctlcluster 16 main status >/dev/null || pg_ctlcluster 16 main start
pg_createcluster --port 55432 --start 16 ftmrestore >/dev/null

source_sql() {
    runuser -u postgres -- psql -X --no-password -v ON_ERROR_STOP=1 -p 5432 -d "$@"
}

restore_sql() {
    runuser -u postgres -- psql -X --no-password -v ON_ERROR_STOP=1 -p 55432 -d "$@"
}

backup() {
    python3 -B "$source_dir/backup" "$@"
}

restore() {
    if [[ "${FTM_TEST_BACKUP_SYSTEMD:-0}" == 1 ]]; then
        ansible-playbook -i /tmp/ftm-backup-fixture.yml "$(dirname "$source_dir")/ansible/restore.yml" \
            -e "ftm_restore_snapshot=$1 ftm_restore_database=$2 ftm_restore_role=$2 ftm_restore_pg_port=55432"
        return
    fi
    python3 -B "$source_dir/restore.py" --port 55432 --database "$2" --role "$2" \
        --id "${1##*/}" --archive "$1"
}

expect_failure() {
    if "$@"; then
        echo "Ожидалась ошибка: $*" >&2
        exit 1
    fi
}

export FTM_BACKUP_FIXTURE_DIR="$archive"
export FTM_BACKUP_FIXTURE_CODE="$source_dir"
release_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "/opt/family-task-manager/releases/$release_sha" /var/lib/family-task-manager
ln -s "releases/$release_sha" /opt/family-task-manager/current
mkdir -m 0700 "$archive"
printf 'family-task-manager\n' > "$archive/.managed-by-family-task-manager"
chmod 0600 "$archive/.managed-by-family-task-manager"
source_sql postgres <<'SQL' >/dev/null
CREATE ROLE ftm_app NOLOGIN;
CREATE DATABASE ftm_prod OWNER ftm_app;
SQL
database_oid="$(source_sql postgres -Atc "SELECT oid FROM pg_database WHERE datname = 'ftm_prod'")"
role_oid="$(source_sql postgres -Atc "SELECT oid FROM pg_roles WHERE rolname = 'ftm_app'")"
printf '{"application":"family-task-manager","state":"installed","pg_port":5432,"pg_cluster":"main","pg_database_oid":%s,"pg_role_oid":%s}\n' \
    "$database_oid" "$role_oid" > /var/lib/family-task-manager/installation.json
chmod 0600 /var/lib/family-task-manager/installation.json

source_sql ftm_prod <<'SQL' >/dev/null
SET ROLE ftm_app;
CREATE TABLE "Families" (id int PRIMARY KEY, title text NOT NULL);
CREATE TABLE "TaskInstances" (id int PRIMARY KEY, family_id int REFERENCES "Families", title text NOT NULL);
CREATE TABLE "__EFMigrationsHistory" ("MigrationId" text PRIMARY KEY);
INSERT INTO "__EFMigrationsHistory" VALUES ('synthetic_migration');
CREATE TABLE qrtz_triggers (trigger_name text PRIMARY KEY);
SQL

if [[ "${FTM_TEST_BACKUP_SYSTEMD:-0}" == 1 ]]; then
    install -d -m 0755 /usr/local/lib/family-task-manager
    export FTM_TEST_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    cat > /tmp/ftm-backup-fixture.yml <<'YAML'
family_task_manager:
  hosts:
    localhost:
      ansible_connection: local
      ansible_python_interpreter: /usr/bin/python3
  vars:
    ftm_backup_public_key: "{{ lookup('ansible.builtin.env', 'FTM_TEST_PUBLIC_KEY') }}"
    ftm_backup_enable_timer: true
family_task_manager_restore:
  hosts:
    localhost:
      ansible_connection: local
      ansible_python_interpreter: /usr/bin/python3
YAML
    ansible-playbook -i /tmp/ftm-backup-fixture.yml "$(dirname "$source_dir")/ansible/backup.yml"
    ansible-playbook -i /tmp/ftm-backup-fixture.yml "$(dirname "$source_dir")/ansible/backup.yml" \
        | tee /tmp/ftm-backup-reapply.log
    grep -Eq 'changed=0 .*failed=0' /tmp/ftm-backup-reapply.log
    systemctl is-active family-task-manager-backup.timer family-task-manager-backup-freshness.timer \
        family-task-manager-backup-read.socket
    backup_access="/usr/local/lib/family-task-manager/backup-access"
    cp -p "$backup_access" /tmp/ftm-backup-access-original
    printf '\n# changed by fixture\n' >> "$backup_access"
    expect_failure ansible-playbook -i /tmp/ftm-backup-fixture.yml "$(dirname "$source_dir")/ansible/backup.yml"
    grep -q '^# changed by fixture$' "$backup_access"
    cp -p /tmp/ftm-backup-access-original "$backup_access"
fi

expect_failure backup --check-freshness
if [[ "${FTM_TEST_BACKUP_SYSTEMD:-0}" == 1 ]]; then
    systemctl start family-task-manager-backup.service
    systemctl start family-task-manager-backup-freshness.service
    runuser -u ftm-backup -- env SSH_ORIGINAL_COMMAND=list /usr/local/lib/family-task-manager/backup-access \
        | python3 -c 'import json, sys; assert len(json.load(sys.stdin)) == 1'
else
    backup
fi
first=( "$archive"/ftm-prod-* )
backup --check-freshness
flock -w 2 /run/lock/family-task-manager.lock python3 -B "$source_dir/backup" --locked --check-freshness
restore "${first[0]}" ftm_restore_empty
[[ "$(restore_sql ftm_restore_empty -Atc 'SELECT count(*) FROM "Families"')" == 0 ]]
[[ "$(restore_sql ftm_restore_empty -Atc 'SELECT count(*) FROM "TaskInstances"')" == 0 ]]
[[ "$(restore_sql ftm_restore_empty -Atc 'SELECT count(*) FROM qrtz_triggers')" == 0 ]]
expect_failure restore "${first[0]}" ftm_restore_empty

source_sql ftm_prod <<'SQL' >/dev/null
SET ROLE ftm_app;
INSERT INTO "Families" VALUES (1, 'Synthetic family');
INSERT INTO "TaskInstances" VALUES (2, 1, 'Synthetic task');
INSERT INTO qrtz_triggers VALUES ('synthetic_reminder');
SQL
sleep 1
backup
newest="$(find "$archive" -mindepth 1 -maxdepth 1 -type d -name 'ftm-prod-*' | sort | tail -n 1)"
mkdir /tmp/ftm-owner-copy
cp -a "$newest" /tmp/ftm-owner-copy/
local_copy="/tmp/ftm-owner-copy/${newest##*/}"

# Исходный PostgreSQL остановлен. Восстановление читает только локальную пару.
pg_ctlcluster 16 main stop
expect_failure backup
[[ "$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)" == 2 ]]
restore "$local_copy" ftm_restore_example
[[ "$(restore_sql ftm_restore_example -Atc 'SELECT title FROM "Families"')" == 'Synthetic family' ]]
[[ "$(restore_sql ftm_restore_example -Atc 'SELECT title FROM "TaskInstances"')" == 'Synthetic task' ]]
[[ "$(restore_sql ftm_restore_example -Atc 'SELECT "MigrationId" FROM "__EFMigrationsHistory"')" == synthetic_migration ]]
[[ "$(restore_sql ftm_restore_example -Atc 'SELECT trigger_name FROM qrtz_triggers')" == synthetic_reminder ]]
[[ "$(restore_sql postgres -Atc "SELECT rolcanlogin FROM pg_roles WHERE rolname='ftm_restore_example'")" == f ]]
printf 'corrupt' >> "$local_copy/database.dump"
expect_failure restore "$local_copy" ftm_restore_corrupt
[[ "$(restore_sql postgres -Atc "SELECT count(*) FROM pg_database WHERE datname='ftm_restore_corrupt'")" == 0 ]]
pg_ctlcluster 16 main start

python3 -B - <<'PY'
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess

root = Path(os.environ["FTM_BACKUP_FIXTURE_DIR"])
reader = Path(os.environ["FTM_BACKUP_FIXTURE_CODE"]) / "backup-socket"
newest = sorted(root.glob("ftm-prod-*"))[-1]

def request(command):
    return subprocess.run(["python3", "-B", reader], input=(command + "\n").encode(), capture_output=True)

listed = request("list")
assert listed.returncode == 0 and struct.unpack("!Q", listed.stdout[:8])[0] == len(listed.stdout[8:])
assert len(json.loads(listed.stdout[8:])) == 2
download = request("read " + newest.name)
assert download.returncode == 0 and download.stdout[8:] == (newest / "database.dump").read_bytes()
for invalid in ("read ../../proc/self/environ", "cat /etc/passwd", "read " + newest.name + ";id"):
    denied = request(invalid)
    assert denied.returncode != 0 and denied.stdout == b""

now = datetime.now(timezone.utc)
for age, suffix in ((timedelta(days=8), "deadbeef"), (timedelta(hours=27), "deadfeed")):
    created = now - age
    snapshot_id = f"ftm-prod-{created:%Y%m%dT%H%M%SZ}-{suffix}"
    target = root / snapshot_id
    shutil.copytree(newest, target)
    metadata_file = target / "manifest.json"
    manifest = json.loads(metadata_file.read_text())
    manifest["id"] = snapshot_id
    manifest["created_utc"] = created.strftime("%Y-%m-%dT%H:%M:%SZ")
    metadata_file.write_text(json.dumps(manifest))
    metadata_file.chmod(0o600)

preserved = Path("/tmp/ftm-recent-copies")
preserved.mkdir()
for snapshot in root.glob("ftm-prod-*"):
    if not snapshot.name.endswith(("-deadbeef", "-deadfeed")):
        shutil.move(snapshot, preserved / snapshot.name)
(root / "subtitles-placeholder").write_text("Keep")
PY

expect_failure backup --check-freshness
backup
backup --check-freshness
[[ -z "$(find "$archive" -maxdepth 1 -name '*-deadbeef' -print)" ]]
[[ -n "$(find "$archive" -maxdepth 1 -name '*-deadfeed' -print)" ]]
[[ "$(cat "$archive/subtitles-placeholder")" == Keep ]]

before="$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)"
mkdir /etc/family-task-manager
for blocked_release in /etc/family-task-manager/blocked /var/lib/family-task-manager/release-transaction.json; do
    touch "$blocked_release"
    expect_failure backup
    backup --check-freshness
    [[ "$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)" == "$before" ]]
    rm -- "$blocked_release"
done

if [[ "${FTM_TEST_BACKUP_SYSTEMD:-0}" == 1 ]]; then
    before="$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)"
    source_sql ftm_prod -c 'BEGIN; LOCK TABLE "Families" IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(6); ROLLBACK;' >/dev/null &
    database_lock=$!
    for _ in {1..100}; do
        if [[ "$(source_sql ftm_prod -Atc "SELECT EXISTS(SELECT FROM pg_locks WHERE mode='AccessExclusiveLock' AND granted)")" == t ]]; then
            break
        fi
        sleep .02
    done
    systemctl start --no-block family-task-manager-backup.service
    for _ in {1..100}; do
        partial="$(find "$archive" -maxdepth 1 -name '.incomplete-*' -print -quit)"
        if [[ -n "$partial" ]]; then
            break
        fi
        sleep .02
    done
    [[ -n "$partial" ]]
    systemctl kill --kill-whom=all --signal=KILL family-task-manager-backup.service
    wait "$database_lock"
    [[ "$(systemctl show --property=Result --value family-task-manager-backup.service)" == signal ]]
    [[ "$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)" == "$before" ]]
    backup --check-freshness
    systemctl start family-task-manager-backup.service
    [[ ! -e "$partial" ]]
fi

if [[ "${FTM_TEST_BACKUP_DISK_FULL:-0}" == 1 ]]; then
    # Контейнер запускается с tmpfs /var/backups размером 2 МиБ.
    before="$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)"
    source_sql ftm_prod <<'SQL' >/dev/null
SET ROLE ftm_app;
CREATE TABLE full_disk AS
SELECT md5(random()::text) || md5(random()::text) || md5(random()::text) AS data FROM generate_series(1, 150000);
SQL
    expect_failure backup
    [[ "$(find "$archive" -maxdepth 1 -name 'ftm-prod-*' | wc -l)" == "$before" ]]
    [[ "$(find "$archive" -maxdepth 1 -name '.incomplete-*' | wc -l)" == 0 ]]
    backup --check-freshness
fi

printf 'Серверные проверки снимков и восстановления PG16 пройдены\n'
