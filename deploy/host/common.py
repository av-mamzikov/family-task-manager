import contextlib
import fcntl
import grp
import json
import os
import pathlib
import pwd
import re
import stat
import subprocess
import tempfile
import time


NAME = "family-task-manager"
APP = pathlib.Path("/opt") / NAME
CONF = pathlib.Path("/etc") / NAME
STATE = pathlib.Path("/var/lib") / NAME
LIB = pathlib.Path("/usr/local/lib") / NAME
LOG = pathlib.Path("/var/log") / NAME
ARCHIVES = pathlib.Path("/var/backups") / NAME
UNIT = pathlib.Path("/etc/systemd/system")
MANIFEST = STATE / "installation.json"
RUNTIME = pathlib.Path("/run") / NAME
LOCK = pathlib.Path("/run/lock") / (NAME + ".lock")
RELEASE_USER = "ftm-release"
RELEASE_HOME = pathlib.Path("/var/lib") / (NAME + "-release-ssh")
SUDOERS = pathlib.Path("/etc/sudoers.d/family-task-manager-release")
HOST_LOCK = pathlib.Path("/usr/local/lib/transcript/host-lock")
RELEASE_UNIT = NAME + "-release.service"
BLOCK = CONF / "blocked"
ADMISSION = CONF / "release-admission"
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")
SNAPSHOT = re.compile(r"ftm-prod-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}")
DB = "ftm_prod"
ROLE = "ftm_app"


class OperationError(Exception):
    pass


def must(condition, message):
    if not condition:
        raise OperationError(message)


def run(*args, capture=False, input=None, timeout=120, env=None):
    result = subprocess.run(
        [str(arg) for arg in args], check=False, text=True, input=input,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None, timeout=timeout, env=env,
    )
    command = " ".join(str(arg) for arg in args[:2])
    must(result.returncode == 0, f"{command} завершился с кодом {result.returncode}")
    return result.stdout.strip() if capture else None


def root_path(path, *, directory=False, mode=None):
    info = path.lstat()
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    must(kind(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
         f"Неожиданный тип или владелец {path}")
    if mode is not None:
        must(stat.S_IMODE(info.st_mode) == mode, f"Неверные права {path}")
    return path


def exists(path):
    return os.path.lexists(path)


def sync_dir(path):
    with contextlib.ExitStack() as stack:
        fd = os.open(path, os.O_DIRECTORY)
        stack.callback(os.close, fd)
        os.fsync(fd)


def atomic(path, content, mode=0o600, owner=None):
    fd, temp = tempfile.mkstemp(dir=path.parent, prefix="." + path.name + "-")
    try:
        with os.fdopen(fd, "wb") as stream:
            if owner is not None:
                os.fchown(stream.fileno(), *owner)
            os.fchmod(stream.fileno(), mode)
            stream.write(content.encode() if isinstance(content, str) else content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, path)
        sync_dir(path.parent)
    finally:
        pathlib.Path(temp).unlink(missing_ok=True)


def save(data):
    atomic(MANIFEST, json.dumps(data, ensure_ascii=False, indent=2) + "\n")


def installation(*states):
    root_path(STATE, directory=True, mode=0o700)
    data = json.loads(root_path(MANIFEST, mode=0o600).read_text())
    must(data.get("application") == NAME and data.get("state") in states,
         "Состояние установки бота не допускает эту операцию")
    return data


@contextlib.contextmanager
def locked(path=LOCK, *, wait=0):
    fd = os.open(path, os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_RDWR, 0o600)
    try:
        must(os.fstat(fd).st_uid == 0 and stat.S_ISREG(os.fstat(fd).st_mode),
             f"Неожиданный владелец или тип блокировки {path}")
        deadline = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError as error:
                if time.monotonic() >= deadline:
                    raise OperationError("Идёт другая операция бота, повторите позже") from error
                time.sleep(1)
        yield
    finally:
        os.close(fd)


def account(name):
    try:
        return pwd.getpwnam(name)
    except KeyError:
        return None


def group(name):
    try:
        return grp.getgrnam(name)
    except KeyError:
        return None


def pg(data, sql, database="postgres"):
    return run("runuser", "-u", "postgres", "--", "/usr/lib/postgresql/16/bin/psql",
               "-XAt", "--no-password", "-v", "ON_ERROR_STOP=1",
               "-h", "/var/run/postgresql", "-p", data["pg_port"], "-d", database,
               capture=True, input=sql)


def db_identity(data):
    return pg(data, f"SELECT oid || ':' || datdba FROM pg_database WHERE datname = '{DB}';")


def role_identity(data):
    return pg(data, f"SELECT oid FROM pg_roles WHERE rolname = '{ROLE}';")


def verify_db(data):
    verify_cluster_identity(data)
    must(role_identity(data) == str(data["pg_role_oid"])
         and db_identity(data) == f"{data['pg_database_oid']}:{data['pg_role_oid']}",
         "Имя либо владелец БД или роли отличаются от манифеста установки")


def verify_cluster_identity(data):
    must(pg(data, "SELECT system_identifier FROM pg_control_system();") == data["pg_system_identifier"],
         "Идентификатор кластера PostgreSQL отличается от манифеста")


def current():
    path = APP / "current"
    if not exists(path):
        return None
    must(path.is_symlink() and path.lstat().st_uid == 0, "Некорректная ссылка current")
    target = os.readlink(path)
    must(re.fullmatch(r"releases/[0-9a-f]{40}", target), "Некорректная цель current")
    root_path(APP / target, directory=True)
    return target.split("/")[1]


def point_to(sha):
    with tempfile.TemporaryDirectory(dir=APP, prefix=".current-") as stage:
        link = pathlib.Path(stage) / "link"
        link.symlink_to(f"releases/{sha}")
        os.replace(link, APP / "current")
        sync_dir(APP)


def active(unit=NAME + ".service"):
    return subprocess.run(["systemctl", "is-active", "--quiet", unit]).returncode == 0


def public_key(value):
    must(re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/=]+(?: [A-Za-z0-9_.@-]+)?", value),
         "Требуется открытый ключ SSH Ed25519")
    run("ssh-keygen", "-lf", "/dev/stdin", capture=True, input=value + "\n")
    return " ".join(value.split()[:2])
