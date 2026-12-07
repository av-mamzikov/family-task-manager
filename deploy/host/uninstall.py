import hashlib
import json
import os
import pathlib
import re
import shutil
import stat

from common import (
    ADMISSION, APP, ARCHIVES, CONF, DB, LIB, LOG, NAME, RELEASE_HOME, RELEASE_USER,
    ROLE, SHA, SNAPSHOT, UNIT, account, active, atomic, db_identity, exists, installation,
    must, pg, role_identity, root_path, run, save, verify_cluster_identity, verify_db,
)


BACKUP_USER = "ftm-backup"
BACKUP_HOME = pathlib.Path("/var/lib/family-task-manager-backup-ssh")
ARCHIVE_MARKER = ARCHIVES / ".managed-by-family-task-manager"
BACKUP_UNITS = [
    NAME + "-backup.timer", NAME + "-backup.service", NAME + "-backup-freshness.timer",
    NAME + "-backup-freshness.service", NAME + "-backup-read.socket", NAME + "-backup-read@.service",
]
BACKUP_FILES = ["backup", "backup-access", "backup-socket", "backup_manifest.py"]
BACKUP_KEY = BACKUP_HOME / ".ssh/authorized_keys"
REMOVAL_DIRS = [RELEASE_HOME, BACKUP_HOME, APP, CONF, LOG]


def owned_paths(data):
    files = {pathlib.Path(path): digest for path, digest in data["files"].items()}
    for path, digest in files.items():
        if exists(path):
            must(hashlib.sha256(root_path(path).read_bytes()).hexdigest() == digest,
                 f"Изменённый файл требует проверки владельца: {path}")
    if exists(UNIT / (NAME + ".service")):
        from provision import verify_unit
        verify_unit()
    for user, uid in ((NAME, data["app_uid"]), (RELEASE_USER, data["release_uid"])):
        entry = account(user)
        must(not entry or entry.pw_uid == uid, f"Незарегистрированная учётная запись {user}")
    backup_paths = [UNIT / unit for unit in BACKUP_UNITS] + [LIB / name for name in BACKUP_FILES]
    if account(BACKUP_USER) or exists(BACKUP_HOME) or any(exists(path) for path in backup_paths):
        root_path(BACKUP_HOME, directory=True, mode=0o755)
        must(root_path(BACKUP_HOME / "managed-by-family-task-manager").read_text().strip() == NAME,
             "Не подтверждено владение учётной записью резервных копий")
        receipt = json.loads(root_path(BACKUP_HOME / "assets.json", mode=0o600).read_text())
        must(not receipt.get("pending_files")
             and set(receipt["files"]) == {str(path) for path in [*backup_paths, BACKUP_KEY]},
             "Манифест резервного копирования неполон")
        entry = account(BACKUP_USER)
        must(not entry or (entry.pw_dir == str(BACKUP_HOME) and entry.pw_uid == receipt["uid"]
                           and entry.pw_gid == receipt["gid"]), "Изменилась учётная запись резервных копий")
        for path in [*backup_paths, BACKUP_KEY]:
            if exists(path):
                must(hashlib.sha256(root_path(path).read_bytes()).hexdigest() == receipt["files"][str(path)],
                     f"Файл резервного копирования изменён вне установки: {path}")
    if exists(LOG):
        info = LOG.lstat()
        must(stat.S_ISDIR(info.st_mode) and info.st_uid == data["app_uid"], "Изменился владелец журналов")
        for path in LOG.iterdir():
            must(path.is_file() and not path.is_symlink() and path.lstat().st_uid == data["app_uid"]
                 and re.fullmatch(r"family-task-manager-\d{8}(?:_\d+)?\.log", path.name),
                 f"Посторонний файл в каталоге журналов: {path}")
    for folder in (APP, CONF, RELEASE_HOME, LIB):
        if exists(folder):
            root_path(folder, directory=True)
    if exists(APP):
        must(all(path.name in ("releases", "current") for path in APP.iterdir()),
             "В каталоге установки найдены посторонние файлы")
        from common import current
        current()
        if exists(APP / "releases"):
            for path in root_path(APP / "releases", directory=True).iterdir():
                must(SHA.fullmatch(path.name), f"Посторонний каталог выпуска: {path}")
                root_path(path, directory=True)
                root_path(path / ".release-digest")
    allowed = {
        CONF: {"host.env", "release-admission", "blocked"},
        RELEASE_HOME: {".ssh"},
        RELEASE_HOME / ".ssh": {"authorized_keys"},
        BACKUP_HOME: {".ssh", "managed-by-family-task-manager", "assets.json"},
        BACKUP_HOME / ".ssh": {"authorized_keys"},
    }
    for folder, entries in allowed.items():
        if exists(folder):
            root_path(folder, directory=True)
            must(all(path.name in entries for path in folder.iterdir()), f"Посторонний объект в {folder}")
    if exists(ARCHIVE_MARKER):
        verify_archives()
    return list(files), [*backup_paths, BACKUP_KEY]


def verify_archives():
    root_path(ARCHIVES, directory=True, mode=0o700)
    must(root_path(ARCHIVE_MARKER).read_text().strip() == NAME, "Архивы принадлежат другой установке")


def snapshot_checksum(snapshot):
    verify_archives()
    must(SNAPSHOT.fullmatch(snapshot), "Укажите идентификатор восстановленного контрольного снимка")
    folder = root_path(ARCHIVES / snapshot, directory=True)
    manifest = json.loads(root_path(folder / "manifest.json").read_text())
    from release import sha256
    must(manifest["id"] == snapshot and manifest["application"] == NAME
         and manifest["environment"] == "production"
         and manifest["sha256"] == sha256(root_path(folder / "database.dump")),
         "Проверка указанного снимка не прошла")


def archive_entries():
    verify_archives()
    entries = [path for path in ARCHIVES.iterdir() if path != ARCHIVE_MARKER]
    for path in entries:
        must(SNAPSHOT.fullmatch(path.name) or re.fullmatch(r"\.incomplete-[a-z_0-9]{8}", path.name)
             or path.name.startswith(".retired-") and SNAPSHOT.fullmatch(path.name[len(".retired-"):]),
             f"Посторонний объект в каталоге архивов: {path}")
        root_path(path, directory=True)
        for file in path.iterdir():
            must(file.name in ("database.dump", "manifest.json"), f"Посторонний объект в снимке: {file}")
            root_path(file)
    return entries


def stop_owned(units):
    for unit in units:
        if exists(UNIT / unit):
            run("systemctl", "stop", unit)
            if unit.endswith((".timer", ".socket")) or unit == NAME + ".service":
                run("systemctl", "disable", unit, capture=True)


def quarantine(path):
    return path.with_name("." + path.name + "-removing")


def remove_directory(path, uid=0):
    retiring = quarantine(path)
    if exists(path):
        must(not exists(retiring), f"Посторонний путь для снятия {retiring}")
        path.rename(retiring)
    if exists(retiring):
        info = retiring.lstat()
        must(stat.S_ISDIR(info.st_mode) and info.st_uid == uid, f"Изменён владелец {retiring}")
        shutil.rmtree(retiring)


def verify_purge_database(data, recovered_id):
    database = db_identity(data)
    if database:
        verify_db(data)
        snapshot_checksum(recovered_id)
    if role_identity(data):
        oid = data["pg_role_oid"]
        database_oid = data["pg_database_oid"]
        must(role_identity(data) == str(oid), "Роль отличается от манифеста")
        foreign = pg(data, f"""
            SELECT EXISTS (
              SELECT 1 FROM pg_shdepend
              WHERE refclassid = 'pg_authid'::regclass AND refobjid = {oid}
                AND dbid <> {database_oid}
                AND NOT (dbid = 0 AND classid = 'pg_database'::regclass AND objid = {database_oid})
            ) OR EXISTS (
              SELECT 1 FROM pg_auth_members WHERE roleid = {oid} OR member = {oid}
            );
        """)
        must(foreign == "f", "У роли бота есть зависимости вне её базы")


def uninstall(purge_db, recovered_id, purge_archives):
    data = installation("installed", "removing", "removed")
    paths, backup_paths = owned_paths(data)
    if data["state"] != "removed" or purge_db:
        verify_cluster_identity(data)
        if role_identity(data):
            must(role_identity(data) == str(data["pg_role_oid"]), "Роль отличается от манифеста")
    if data["state"] == "installed":
        verify_db(data)
        must(not any(exists(quarantine(path)) for path in REMOVAL_DIRS),
             "Найдены посторонние каталоги, предназначенные для снятия")
    if purge_db:
        expected = f"DELETE {data['hostname']} 16/{data['pg_cluster']} {DB}"
        must(purge_db == expected, f"Требуется точное подтверждение {expected}")
        verify_purge_database(data, recovered_id)
    if purge_archives:
        expected = f"DELETE {data['hostname']} {ARCHIVES}"
        must(purge_archives == expected, f"Требуется точное подтверждение {expected}")
        if exists(ARCHIVES):
            archive_entries()
        must(data.get("archive_purge_started") or not exists(quarantine(ARCHIVES)),
             "Найден посторонний каталог для удаления архивов")
    if data["state"] != "removed":
        if exists(ADMISSION):
            atomic(ADMISSION, "")
        data["state"] = "removing"
        save(data)
        stop_owned([NAME + ".service", *BACKUP_UNITS[:4], BACKUP_UNITS[4]])
        readers = run("systemctl", "list-units", "--plain", "--no-legend",
                      NAME + "-backup-read@*.service", capture=True)
        for record in readers.splitlines():
            unit = record.split()[0]
            if active(unit):
                run("systemctl", "stop", unit)
        if role_identity(data):
            pg(data, f"ALTER ROLE {ROLE} NOLOGIN;")
        for path in paths + backup_paths:
            path.unlink(missing_ok=True)
        run("systemctl", "daemon-reload")
        for user in (RELEASE_USER, BACKUP_USER, NAME):
            if account(user):
                run("userdel", user)
        for path in REMOVAL_DIRS:
            remove_directory(path, data["app_uid"] if path == LOG else 0)
        if exists(LIB) and not any(LIB.iterdir()):
            LIB.rmdir()
        data["state"] = "removed"
        save(data)
        print("FTM_REMOVED")
    if purge_db:
        if db_identity(data):
            pg(data, f"DROP DATABASE {DB};")
        if role_identity(data):
            pg(data, f"DROP ROLE {ROLE};")
        print("FTM_REMOVED")
    if purge_archives and (exists(ARCHIVES) or exists(quarantine(ARCHIVES))):
        data["archive_purge_started"] = True
        save(data)
        remove_directory(ARCHIVES)
        data.pop("archive_purge_started")
        save(data)
        print("FTM_REMOVED")
