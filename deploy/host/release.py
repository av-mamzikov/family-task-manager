import contextlib
import hashlib
import json
import os
import pathlib
import re
import shutil
import tarfile
import tempfile
import time
import urllib.request

from common import (
    ADMISSION, APP, BLOCK, CONF, LIB, NAME, RELEASE_UNIT, RUNTIME, SHA, STATE,
    active, atomic, current, installation, must, pg, point_to, root_path, run, sync_dir, verify_db, DB,
)


MAX_ARCHIVE = 128 * 2**20
MAX_RELEASE = 512 * 2**20
PENDING = STATE / "release-transaction.json"
EARLY = STATE / "release-before-start"
LAST_GOOD = STATE / "last-verified-release"
TRIAL = RUNTIME / "release-trial"
SERVICE = NAME + ".service"


def admitted(sha, digest):
    value = root_path(ADMISSION, mode=0o600).read_text().strip()
    expected = f"{sha} {digest}"
    must(value in (expected, f"{expected} recovery"), "SHA и SHA256 не допущены для текущего выпуска")
    return value.endswith(" recovery")


def sha256(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def extract(archive, directory):
    seen = set()
    total = 0
    with tarfile.open(archive, "r:gz") as payload:
        for item in payload:
            path = pathlib.PurePosixPath(item.name)
            must(not path.is_absolute() and ".." not in path.parts
                 and all(not part.startswith(".") for part in path.parts)
                 and (item.isdir() or item.isreg()), "Недопустимый элемент в архиве выпуска")
            must(path not in seen and len(seen) < 10000, "Повтор или избыток элементов в архиве выпуска")
            seen.add(path)
            target = directory / path
            if item.isdir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                total += item.size
                must(total <= MAX_RELEASE, "Распакованный выпуск превышает лимит")
                target.parent.mkdir(parents=True, exist_ok=True)
                with payload.extractfile(item) as source, target.open("xb") as destination:
                    shutil.copyfileobj(source, destination)
    for name in ("FamilyTaskManager.Host.dll", "FamilyTaskManager.Host.runtimeconfig.json",
                 "FamilyTaskManager.Host.deps.json"):
        root_path(directory / name)
    runtime = json.loads((directory / "FamilyTaskManager.Host.runtimeconfig.json").read_text())
    options = runtime["runtimeOptions"]
    must(options["tfm"] == "net10.0" and any(
        framework["name"] == "Microsoft.AspNetCore.App" and framework["version"].startswith("10.")
        for framework in options.get("frameworks", [])
    ), "Требуется framework-dependent Host на ASP.NET Core 10")


def release_dir(sha):
    return root_path(APP / "releases" / sha, directory=True, mode=0o755)


def stage(sha, digest, archive):
    releases = root_path(APP / "releases", directory=True, mode=0o755)
    final = releases / sha
    must(sha256(root_path(archive)) == digest, "SHA256 архива не совпадает")
    if final.exists() or final.is_symlink():
        must(root_path(release_dir(sha) / ".release-digest").read_text().strip() == digest,
             "Архив не совпадает с уже подготовленной версией")
        return
    with tempfile.TemporaryDirectory(dir=releases, prefix=".stage-") as work:
        unpacked = pathlib.Path(work) / "release"
        unpacked.mkdir(mode=0o755)
        extract(archive, unpacked)
        atomic(unpacked / ".release-digest", digest + "\n", mode=0o644)
        os.rename(unpacked, final)
        sync_dir(releases)


def healthy(data):
    deadline = time.monotonic() + 85
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    while time.monotonic() < deadline:
        if not active():
            return False
        pid = run("systemctl", "show", SERVICE, "-p", "MainPID", "--value", capture=True)
        listeners = run("ss", "-Hlnpt", "sport", "=", f":{data['http_port']}", capture=True).splitlines()
        if not listeners:
            time.sleep(1)
            continue
        if len(listeners) != 1 or f"127.0.0.1:{data['http_port']}" not in listeners[0].split() \
                or not re.search(rf"\bpid={pid}(?:,|\))", listeners[0]):
            return False
        try:
            with opener.open(f"http://127.0.0.1:{data['http_port']}/health", timeout=2) as response:
                reported = response.status == 200 and json.load(response)["status"] == "Healthy"
        except (OSError, ValueError, KeyError, TypeError):
            reported = False
        if reported and active():
            return True
        time.sleep(2)
    return False


def assert_empty(data):
    unclean = pg(data, """SELECT count(*) FROM pg_namespace
        WHERE nspname NOT LIKE 'pg_%' AND nspname NOT IN ('information_schema', 'public');
        SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace;""", DB)
    must(unclean.splitlines() == ["0", "0"], "Первая активация требует пустой базы ftm_prod")


def remember(sha, previous):
    atomic(LAST_GOOD, (sha + "\n" + (previous + "\n" if previous and previous != sha else "")))
    for directory in (APP / "releases").iterdir():
        if SHA.fullmatch(directory.name) and directory.name not in (sha, previous):
            root_path(directory / ".release-digest")
            shutil.rmtree(root_path(directory, directory=True, mode=0o755))


def activate(sha, data, previous):
    root_path(RUNTIME, directory=True, mode=0o700)
    atomic(TRIAL, sha + "\n")
    atomic(PENDING, json.dumps({"candidate": sha, "previous": previous}) + "\n")
    point_to(sha)
    atomic(BLOCK, sha + "\n")
    run("systemctl", "start", SERVICE)
    must(healthy(data), "Кандидат не прошёл проверку /health")
    run("systemctl", "enable", SERVICE, capture=True)
    remember(sha, previous)
    EARLY.unlink(missing_ok=True)
    PENDING.unlink()
    sync_dir(STATE)
    BLOCK.unlink()
    sync_dir(CONF)


def release(sha, digest, archive):
    data = installation("installed")
    from provision import verify_hba, verify_resources
    verify_resources(data)
    verify_hba(data)
    recovery = admitted(sha, digest)
    blocked = BLOCK.exists() or PENDING.exists()
    must(recovery == blocked, "Допуск не соответствует состоянию после запуска")
    verify_db(data)
    stage(sha, digest, archive)
    previous = current()
    if recovery:
        run("systemctl", "stop", SERVICE)
        verified = root_path(LAST_GOOD, mode=0o600).read_text().splitlines() if LAST_GOOD.exists() else []
        activate(sha, data, verified[0] if verified else None)
        atomic(ADMISSION, "")
        return
    if previous == sha:
        must(healthy(data), "Действующая версия не прошла проверку /health")
        return
    if not previous:
        must(not active(), "Уже запущен неизвестный экземпляр бота")
        assert_empty(data)
        activate(sha, data, None)
        return
    atomic(EARLY, previous + "\n")
    run("systemctl", "stop", SERVICE)
    run(LIB / "backup", "--locked", "--check-freshness", timeout=180)
    run(LIB / "backup", "--locked", timeout=900)
    activate(sha, data, previous)


def recover(sha, confirmation):
    data = installation("installed")
    from provision import verify_hba, verify_resources
    verify_resources(data)
    verify_hba(data)
    must(confirmation == f"SCHEMA COMPATIBLE {sha}" and (BLOCK.exists() or PENDING.exists()),
         f"После сверки EF, Quartz и состояния БД подтвердите SCHEMA COMPATIBLE {sha}")
    verify_db(data)
    release_dir(sha)
    record = json.loads(root_path(PENDING, mode=0o600).read_text()) if PENDING.exists() else {}
    previous = record.get("previous")
    if previous:
        release_dir(previous)
    run("systemctl", "stop", SERVICE)
    activate(sha, data, previous if sha != previous else None)


def allowed_to_start():
    installation("installed")
    if not BLOCK.exists() and not PENDING.exists():
        return
    must(active(RELEASE_UNIT) and root_path(TRIAL, mode=0o600).read_text().strip() == current()
         and root_path(BLOCK, mode=0o600).read_text().strip() == current(),
         "Автозапуск заблокирован до проверки схемы")


def stop_unverified():
    TRIAL.unlink(missing_ok=True)
    if BLOCK.exists():
        run("systemctl", "stop", SERVICE)
        run("systemctl", "disable", SERVICE, capture=True)
        EARLY.unlink(missing_ok=True)
        return
    if EARLY.exists():
        previous = root_path(EARLY, mode=0o600).read_text().strip()
        must(SHA.fullmatch(previous), "Некорректная версия для возврата до запуска")
        release_dir(previous)
        point_to(previous)
        PENDING.unlink(missing_ok=True)
        run("systemctl", "start", SERVICE)
        EARLY.unlink()
    elif PENDING.exists():
        (APP / "current").unlink(missing_ok=True)
        PENDING.unlink()


def run_transaction(*arguments):
    run("systemd-run", "--wait", "--collect", "--unit", RELEASE_UNIT,
        "--property=RuntimeDirectory=family-task-manager", "--property=RuntimeDirectoryMode=0700",
        "--property=TimeoutStopSec=60", "--property=RuntimeMaxSec=25min",
        f"--property=ExecStopPost={LIB}/ftm-admin guard-release",
        LIB / "ftm-admin", *arguments, timeout=1600)


def clean_upload(archive):
    with contextlib.suppress(FileNotFoundError):
        archive.unlink()
