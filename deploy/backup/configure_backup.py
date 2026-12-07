import base64
import binascii
import grp
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import stat
import struct
import subprocess
import sys
import tempfile

from backup_manifest import (
    APPLICATION, BACKUPS, DIGEST_PATTERN, MARKER, installation, locked, open_file, sync_directory,
    trusted_dir, trusted_path, verify_backup_directory,
)


ACCOUNT = "ftm-backup"
HOME = Path("/var/lib/family-task-manager-backup-ssh")
AUTHORIZED_KEYS = HOME / ".ssh" / "authorized_keys"
ASSETS = HOME / "assets.json"
LIB = Path("/usr/local/lib/family-task-manager")
UNITS = Path("/etc/systemd/system")
SOCKET = "family-task-manager-backup-read.socket"
TIMER = "family-task-manager-backup.timer"
FRESHNESS_TIMER = "family-task-manager-backup-freshness.timer"
FILES = {
    LIB / "backup": 0o755,
    LIB / "backup-access": 0o755,
    LIB / "backup-socket": 0o755,
    LIB / "backup_manifest.py": 0o644,
    UNITS / "family-task-manager-backup.service": 0o644,
    UNITS / TIMER: 0o644,
    UNITS / "family-task-manager-backup-freshness.service": 0o644,
    UNITS / FRESHNESS_TIMER: 0o644,
    UNITS / "family-task-manager-backup-read@.service": 0o644,
    UNITS / SOCKET: 0o644,
}


def account_exists():
    try:
        account = pwd.getpwnam(ACCOUNT)
    except KeyError:
        return False
    expected_gid = grp.getgrnam(ACCOUNT).gr_gid
    if account.pw_dir != str(HOME) or account.pw_shell != "/bin/sh" or account.pw_gid != expected_gid:
        raise ValueError(f"Параметры существующей учётной записи {ACCOUNT} отличаются")
    if set(os.getgrouplist(ACCOUNT, expected_gid)) != {expected_gid}:
        raise ValueError(f"Учётная запись {ACCOUNT} входит в посторонние группы")
    return True


def root_file(path, mode):
    if not stat.S_ISREG(trusted_path(path, mode).st_mode):
        raise ValueError(f"Ожидался файл: {path}")


def put_file(path, data, mode):
    if path.exists() or path.is_symlink():
        root_file(path, mode)
        with open_file(path) as old:
            if old.read() == data:
                return False
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as new:
        temporary = Path(new.name)
        try:
            new.write(data)
            new.flush()
            os.fchmod(new.fileno(), mode)
            os.fsync(new.fileno())
            temporary.replace(path)
            sync_directory(path.parent)
        finally:
            temporary.unlink(missing_ok=True)
    return True


def make_owned_directory(path, mode, marker, data):
    with tempfile.TemporaryDirectory(prefix=f".{APPLICATION}-", dir=path.parent) as directory:
        staging = Path(directory)
        staging.chmod(mode)
        put_file(staging / marker, data, 0o600)
        staging.rename(path)
        sync_directory(path.parent)


def existing_files(files):
    old = {}
    pending = {}
    if ASSETS.exists() or ASSETS.is_symlink():
        root_file(ASSETS, 0o600)
        with open_file(ASSETS) as handle:
            receipt = json.load(handle)
        account = pwd.getpwnam(ACCOUNT)
        if not isinstance(receipt, dict) or (receipt.get("uid"), receipt.get("gid")) != (account.pw_uid, account.pw_gid):
            raise ValueError("Учётная запись чтения не соответствует манифесту")
        old = receipt.get("files")
        pending = receipt.get("pending_files", {})
        for hashes in (old, pending):
            if not isinstance(hashes, dict) or any(
                Path(path) not in files or not isinstance(digest, str) or not re.fullmatch(DIGEST_PATTERN, digest)
                for path, digest in hashes.items()
            ):
                raise ValueError("Манифест содержит неожиданный ресурс резервного копирования")
    observed = {}
    for path, (_, mode) in files.items():
        key = str(path)
        if path.exists() or path.is_symlink():
            root_file(path, mode)
            with open_file(path) as file:
                digest = hashlib.file_digest(file, "sha256").hexdigest()
            if digest not in (old.get(key), pending.get(key)):
                raise ValueError(f"Файл резервного копирования не соответствует манифесту: {path}")
            observed[key] = digest
        elif key in old:
            raise ValueError(f"Отсутствует установленный файл резервного копирования: {path}")
    return observed, bool(pending)


def write_receipt(account, hashes, pending=None):
    receipt = {"uid": account.pw_uid, "gid": account.pw_gid, "files": hashes}
    if pending is not None:
        receipt["pending_files"] = pending
    put_file(ASSETS, (json.dumps(receipt, indent=2, sort_keys=True) + "\n").encode(), 0o600)


def group_exists():
    try:
        grp.getgrnam(ACCOUNT)
    except KeyError:
        return False
    return True


def validate_key(key):
    match = re.fullmatch(r"ssh-ed25519 ([A-Za-z0-9+/]+={0,2})(?: [^\r\n]+)?", key)
    if not match:
        raise ValueError("Ожидался один открытый ключ SSH формата ssh-ed25519")
    raw = base64.b64decode(match[1], validate=True)
    if len(raw) != 51 or raw[:19] != struct.pack("!I", 11) + b"ssh-ed25519" + struct.pack("!I", 32):
        raise ValueError("Некорректный открытый ключ SSH")
    return f"ssh-ed25519 {match[1]}"


def configure(source, public_key, enable_timer):
    installation()
    files = {path: ((source / path.name).read_text(encoding="utf-8").encode(), mode)
             for path, mode in FILES.items()}
    command = shlex.quote(str(LIB / "backup-access"))
    files[AUTHORIZED_KEYS] = (f'restrict,command="{command}" {public_key}\n'.encode(), 0o644)
    marker = HOME / "managed-by-family-task-manager"
    marker_content = (APPLICATION + "\n").encode()
    account_managed = HOME.exists() or HOME.is_symlink()
    if account_managed:
        trusted_dir(HOME, 0o755)
        root_file(marker, 0o600)
        if marker.read_bytes() != marker_content:
            raise ValueError("Каталог SSH не принадлежит семейному боту")
        account_exists()
    elif group_exists() or account_exists() or any(path.exists() or path.is_symlink() for path in FILES):
        raise ValueError("Обнаружена учётная запись или файл резервного копирования неизвестного владельца")
    if BACKUPS.exists() or BACKUPS.is_symlink():
        verify_backup_directory()
    trusted_dir(LIB, 0o755)
    if AUTHORIZED_KEYS.parent.exists() or AUTHORIZED_KEYS.parent.is_symlink():
        trusted_dir(AUTHORIZED_KEYS.parent, 0o755)
    observed, had_pending = existing_files(files)
    expected = {str(path): hashlib.sha256(data).hexdigest() for path, (data, _) in files.items()}

    changed = False
    if not account_managed:
        make_owned_directory(HOME, 0o755, marker.name, marker_content)
        changed = True
    if not group_exists():
        subprocess.run(["/usr/sbin/groupadd", "--system", ACCOUNT], check=True)
        changed = True
    if not account_exists():
        subprocess.run(
            ["/usr/sbin/useradd", "--system", "--gid", ACCOUNT, "--no-create-home", "--home-dir", HOME,
             "--shell", "/bin/sh", ACCOUNT],
            check=True,
        )
        changed = True
    if not BACKUPS.exists():
        make_owned_directory(BACKUPS, 0o700, MARKER, marker_content)
        changed = True
    if observed != expected or had_pending:
        account = pwd.getpwnam(ACCOUNT)
        write_receipt(account, observed, expected)
        AUTHORIZED_KEYS.parent.mkdir(mode=0o755, exist_ok=True)
        for path, (data, mode) in files.items():
            put_file(path, data, mode)
        subprocess.run(["/usr/bin/systemctl", "daemon-reload"], check=True)
        write_receipt(account, expected)
        changed = True
    units = [SOCKET, TIMER, FRESHNESS_TIMER] if enable_timer else [SOCKET]
    for unit in units:
        enabled = subprocess.run(["/usr/bin/systemctl", "is-enabled", "--quiet", unit]).returncode == 0
        active = subprocess.run(["/usr/bin/systemctl", "is-active", "--quiet", unit]).returncode == 0
        if not (enabled and active):
            subprocess.run(["/usr/bin/systemctl", "enable", "--now", unit], check=True)
            changed = True
    print("changed" if changed else "unchanged")


if __name__ == "__main__":
    os.umask(0o022)
    try:
        with locked():
            configure(Path(sys.argv[1]), validate_key(sys.argv[2]), sys.argv[3] == "true")
    except (OSError, LookupError, ValueError, binascii.Error, subprocess.CalledProcessError) as error:
        sys.exit(f"Подготовка резервного копирования: {error}")
