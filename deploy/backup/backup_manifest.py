import contextlib
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess


APPLICATION = "family-task-manager"
BACKUPS = Path("/var/backups/family-task-manager")
INSTALLATION = Path("/var/lib/family-task-manager/installation.json")
LOCK = Path("/run/lock/family-task-manager.lock")
MARKER = ".managed-by-family-task-manager"
MANIFEST = "manifest.json"
DUMP = "database.dump"
ID_PATTERN = r"ftm-prod-([0-9]{8}T[0-9]{6}Z)-[0-9a-f]{8}"
SHA_PATTERN = r"[0-9a-f]{40}"
DIGEST_PATTERN = r"[0-9a-f]{64}"
UTC_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
PG_BIN = Path("/usr/lib/postgresql/16/bin")
PG_SOCKET = "/var/run/postgresql"
PG_ENV = {"LANG": "C", "PATH": "/usr/sbin:/usr/bin", "PGCONNECT_TIMEOUT": "5"}


def trusted_path(path, mode):
    metadata = path.lstat()
    if metadata.st_uid != 0 or stat.S_IMODE(metadata.st_mode) != mode or path.is_symlink():
        raise ValueError(f"Недопустимый владелец, тип или режим: {path}")
    return metadata


def trusted_dir(path, mode):
    if not stat.S_ISDIR(trusted_path(path, mode).st_mode):
        raise ValueError(f"Ожидался каталог: {path}")


@contextlib.contextmanager
def locked():
    descriptor = os.open(LOCK, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "rb") as lock:
        metadata = os.fstat(lock.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_mode & 0o022:
            raise ValueError("Недопустимый файл блокировки семейного бота")
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def open_file(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    file = os.fdopen(descriptor, "rb")
    if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
        file.close()
        raise ValueError(f"Ожидался обычный файл: {path}")
    return file


def sync_directory(path):
    descriptor = os.open(path, os.O_NOFOLLOW | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def load_json(path):
    with open_file(path) as file:
        return json.loads(file.read(16385))


def snapshot_time(manifest, snapshot_id):
    match = re.fullmatch(ID_PATTERN, snapshot_id)
    if not isinstance(manifest, dict) or not match or manifest.get("id") != snapshot_id:
        raise ValueError("Некорректный идентификатор снимка")
    if manifest.get("application") != APPLICATION or manifest.get("environment") != "production":
        raise ValueError("Манифест другого приложения или окружения")
    if not re.fullmatch(SHA_PATTERN, str(manifest.get("release_sha", ""))):
        raise ValueError("Некорректный SHA релиза")
    if not re.fullmatch(DIGEST_PATTERN, str(manifest.get("sha256", ""))):
        raise ValueError("Некорректная контрольная сумма дампа")
    created = datetime.strptime(str(manifest.get("created_utc", "")), UTC_FORMAT).replace(tzinfo=timezone.utc)
    if created.strftime(UTC_FORMAT) != manifest["created_utc"] or created.strftime("%Y%m%dT%H%M%SZ") != match[1]:
        raise ValueError("Время снимка не соответствует манифесту")
    return created


def installation():
    metadata = INSTALLATION.lstat()
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_mode & 0o022:
        raise ValueError("Манифест установки бота должен принадлежать root")
    manifest = load_json(INSTALLATION)
    if not isinstance(manifest, dict) or manifest.get("application") != APPLICATION or manifest.get("state") != "installed":
        raise ValueError("Отсутствует активная установка семейного бота")
    port = manifest.get("pg_port")
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("Некорректный порт PostgreSQL в манифесте установки")
    return manifest


def verify_backup_directory():
    trusted_dir(BACKUPS, 0o700)
    trusted_path(BACKUPS / MARKER, 0o600)
    with open_file(BACKUPS / MARKER) as file:
        if file.read(64) != (APPLICATION + "\n").encode():
            raise ValueError("Каталог копий не принадлежит семейному боту")


def read_snapshot(directory):
    trusted_dir(directory, 0o700)
    trusted_path(directory / MANIFEST, 0o600)
    trusted_path(directory / DUMP, 0o600)
    manifest = load_json(directory / MANIFEST)
    created = snapshot_time(manifest, directory.name)
    if not stat.S_ISREG((directory / DUMP).lstat().st_mode):
        raise ValueError("Снимок не содержит файл дампа")
    return created, manifest


def available_snapshots():
    snapshots = []
    for path in BACKUPS.iterdir():
        if not re.fullmatch(ID_PATTERN, path.name):
            continue
        try:
            snapshots.append(read_snapshot(path))
        except (OSError, ValueError):
            continue
    return sorted(snapshots, key=lambda snapshot: (snapshot[0], snapshot[1]["id"]))


def digest(file):
    return hashlib.file_digest(file, "sha256").hexdigest()


def postgres(command, port, db, *options, **kwargs):
    return subprocess.run(
        ["/usr/sbin/runuser", "-u", "postgres", "--", str(PG_BIN / command),
         "--host", PG_SOCKET, "--port", str(port), "--dbname", db, *options],
        env=PG_ENV, check=True, **kwargs,
    )


def sql(port, db, statement):
    result = postgres(
        "psql", port, db, "--no-psqlrc", "--no-password", "--set", "ON_ERROR_STOP=1",
        "--quiet", "--tuples-only", "--no-align", input=statement, text=True, stdout=subprocess.PIPE,
    )
    return result.stdout.strip()
