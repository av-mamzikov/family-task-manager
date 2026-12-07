import base64
import hashlib
import hmac
import json
import os
import pathlib
import platform
import re
import secrets
import shutil
import socket
import stat
import subprocess
import urllib.error
import urllib.parse
import urllib.request

from common import (
    ADMISSION, APP, ARCHIVES, CONF, DB, HOST_LOCK, LIB, LOG, MANIFEST, NAME,
    RELEASE_HOME, RELEASE_USER, ROLE, STATE, SUDOERS, UNIT, account, active,
    atomic, db_identity, exists, group, installation, must, pg, public_key,
    role_identity, root_path, run, save, verify_db, OperationError,
)


SOURCE = pathlib.Path(__file__).parent
FILES = {
    UNIT / (NAME + ".service"): ("family-task-manager.service", 0o644),
    LIB / "ftm-admin": ("ftm-admin", 0o755),
    LIB / "common.py": ("common.py", 0o644),
    LIB / "provision.py": ("provision.py", 0o644),
    LIB / "release.py": ("release.py", 0o644),
    LIB / "uninstall.py": ("uninstall.py", 0o644),
    LIB / "release-access": ("release-access", 0o755),
    LIB / "receive": ("receive", 0o755),
    SUDOERS: ("sudoers-release", 0o440),
}
HBA = f"""# BEGIN {NAME}
host {DB} {ROLE} 127.0.0.1/32 scram-sha-256
local all {ROLE} reject
host all,replication {ROLE} all reject
# END {NAME}
"""


def fetch_ok(url):
    with urllib.request.urlopen(url, timeout=10) as response:
        must(200 <= response.status < 300, "HTTP-проверка не прошла")
        return response.read(65536)


def baseline(neighbors):
    must(len(neighbors["units"]) >= 2 and len(neighbors["urls"]) >= 2
         and neighbors["timers"] and neighbors["metrics_command"],
         "Укажите службы, проверки обеих сред, таймеры и проверку свежести метрик")
    pids = {}
    private = set(neighbors["private_paths"])
    must(len(private), "Укажите расположение файлов данных и секретов соседней службы")
    for service in neighbors["units"] + neighbors["timers"]:
        must(re.fullmatch(r"[a-zA-Z0-9._@-]+\.(?:service|timer)", service) and active(service),
             f"Соседняя служба или таймер недоступны: {service}")
        pids[service] = run("systemctl", "show", service, "-p", "MainPID", "--value", capture=True)
        private.update(run("systemctl", "show", service, "-p", "FragmentPath", "-p", "DropInPaths",
                           "--value", capture=True).split())
    for path in private:
        must(re.fullmatch(r"/[A-Za-z0-9._@/+-]+", path) and pathlib.Path(path).exists()
             and pathlib.Path(path).resolve() != pathlib.Path("/")
             and not any(existing.is_relative_to(pathlib.Path(path).resolve())
                         for existing in (LIB, APP, CONF, LOG, STATE, pathlib.Path("/usr/bin/dotnet"))),
             f"Неподдерживаемый путь к соседнему ресурсу: {path}")
    for url in neighbors["urls"]:
        fetch_ok(url)
    run(*neighbors["metrics_command"], capture=True)
    return {
        "pids": pids,
        "listening": run("ss", "-lntup", capture=True).splitlines(),
        "clusters": run("pg_lsclusters", "-h", capture=True).splitlines()
        if shutil.which("pg_lsclusters") else [],
        "mem_available_mib": available_memory(),
        "root_available_mib": shutil.disk_usage("/").free // 2**20,
        "metrics": "fresh",
        "private_paths": sorted(private),
    }


def available_memory():
    line = next(line for line in pathlib.Path("/proc/meminfo").read_text().splitlines()
                if line.startswith("MemAvailable:"))
    return int(line.split()[1]) // 1024


def cluster(lines):
    if not lines:
        return None
    fields = lines[0].split()
    must(len(lines) == 1 and len(fields) >= 5 and fields[0] == "16"
         and fields[3] == "online" and fields[4] == "postgres",
         "Нужен единственный работающий штатный кластер PostgreSQL 16")
    return {"pg_port": int(fields[2]), "pg_cluster": fields[1]}


def check_cluster(data):
    values = pg(data, "SHOW server_version_num; SHOW listen_addresses;").splitlines()
    must(len(values) == 2 and 160000 <= int(values[0]) < 170000
         and set(address.strip() for address in values[1].split(",")) <= {"localhost", "127.0.0.1", "::1"},
         "PG16 должна слушать только loopback")
    with socket.create_connection(("127.0.0.1", data["pg_port"]), timeout=5):
        pass


def validate_config(config):
    port = config["http_port"]
    must(type(port) is int and 1024 <= port <= 65535, "Введите отдельный HTTP-порт от 1024 до 65535")
    must(re.fullmatch(r"[0-9]{5,}:[a-zA-Z0-9_-]{20,}", config["telegram_token"]),
         "Проверьте формат токена Telegram")
    must(re.fullmatch(r"[a-zA-Z0-9_]{5,32}", config["telegram_username"]),
         "Проверьте имя Telegram-бота")
    must(re.fullmatch(r"[a-zA-Z0-9_-]{32,128}", config["pg_password"]),
         "Используйте пароль из 32–128 букв, цифр, дефисов и подчёркиваний")
    url = config["chat_url"]
    must(re.fullmatch(r"https://[a-zA-Z0-9.-]+(?:/[^\s\"'\\;`$]*)?", url) and
         urllib.parse.urlsplit(url).hostname, "Укажите HTTPS-ссылку на чат")
    public_key(config["release_public_key"])


def verify_telegram(config):
    try:
        body = json.loads(fetch_ok("https://api.telegram.org/bot" + config["telegram_token"] + "/getMe"))
    except (OSError, ValueError, OperationError, urllib.error.URLError):
        raise OperationError("Не удалось выполнить Telegram getMe") from None
    must(body.get("ok") is True
         and body.get("result", {}).get("username", "").lower() == config["telegram_username"].lower(),
         "Ответ Telegram getMe не совпал с ожидаемым именем бота")


def host_config():
    return dict(line.split("=", 1) for line in pathlib.Path("/etc/os-release").read_text().splitlines()
                if "=" in line)


def verify_resources(data):
    env_file = root_path(CONF / "host.env", mode=0o600)
    must(hashlib.sha256(env_file.read_bytes()).hexdigest() == data["environment_sha256"],
         "Конфигурация запуска изменена вне установки")
    for path, digest in data["files"].items():
        file = root_path(pathlib.Path(path))
        must(hashlib.sha256(file.read_bytes()).hexdigest() == digest, f"Файл изменён вне установки: {file}")
    for path, mode in ((APP, 0o755), (APP / "releases", 0o755), (CONF, 0o700),
                       (LIB, 0o755), (RELEASE_HOME, 0o755), (RELEASE_HOME / ".ssh", 0o755)):
        root_path(path, directory=True, mode=mode)
    app_user = account(NAME)
    release_user = account(RELEASE_USER)
    must(app_user and app_user.pw_uid == data["app_uid"] and app_user.pw_gid == data["app_gid"],
         "Учётная запись службы отличается от манифеста")
    must(release_user and release_user.pw_uid == data["release_uid"]
         and release_user.pw_dir == str(RELEASE_HOME), "Учётная запись выпуска отличается от манифеста")
    logfile = LOG.lstat()
    must(stat.S_ISDIR(logfile.st_mode) and logfile.st_uid == data["app_uid"]
         and not logfile.st_mode & 0o027, "Владелец или права каталога журналов изменились")
    verify_unit()


def verify_unit():
    fields = run("systemctl", "show", NAME + ".service", "-p", "FragmentPath", "-p", "DropInPaths",
                 capture=True).splitlines()
    must(set(fields) == {f"FragmentPath={UNIT / (NAME + '.service')}", "DropInPaths="},
         "Путь службы либо её drop-in отличается от установки")


def preflight(config):
    os_config = host_config()
    must(os_config["ID"] == "ubuntu" and os_config["VERSION_ID"].strip('"') == "24.04"
         and platform.machine() == "x86_64", "Нужна Ubuntu 24.04 x64")
    validate_config(config)
    root_path(HOST_LOCK, mode=0o755)
    before = baseline(config["neighbors"])
    must(before["mem_available_mib"] >= 400 and before["root_available_mib"] >= 5120,
         "Недостаточно доступной памяти или места на диске")
    data = cluster(before["clusters"])
    if data:
        check_cluster(data)
    verify_telegram(config)
    if exists(MANIFEST):
        installed = installation("installed")
        must(data and all(data[key] == installed[key] for key in data)
             and config["http_port"] == installed["http_port"], "Изменились порты или кластер установки")
        verify_resources(installed)
        must(installed["baseline"]["private_paths"] == before["private_paths"],
             "Пути изоляции соседней службы изменились, нужна проверка оператора")
        verify_db(installed)
        verify_hba(installed)
        if not active():
            check_http_port(config["http_port"])
    else:
        paths = (APP, CONF, STATE, LIB, LOG, ARCHIVES, RELEASE_HOME, SUDOERS,
                 STATE.with_name(NAME + "-backup-ssh"), UNIT / (NAME + ".service"))
        must(all(not exists(path) for path in paths), "Найден незарегистрированный путь бота")
        unit_files = run("systemctl", "list-unit-files", "--no-legend", "--no-pager", capture=True)
        must(not any(line.startswith(NAME) for line in unit_files.splitlines()),
             "Найдена незарегистрированная systemd-служба бота")
        for directory in (UNIT, pathlib.Path("/run/systemd/system"), pathlib.Path("/usr/lib/systemd/system")):
            must(not any(path.name.endswith(".d") for path in directory.glob(NAME + "*")),
                 f"Найден незарегистрированный drop-in службы бота: {directory}")
        must(all(not account(user) and not group(user) for user in (NAME, RELEASE_USER, "ftm-backup")),
             "Найдена незарегистрированная системная учётная запись или группа")
        check_http_port(config["http_port"])
        if data:
            must(not db_identity(data) and not role_identity(data) and NAME not in hba_path(data).read_text(),
                 "Имя БД, роли или правило pg_hba уже заняты")
    print(json.dumps(before, ensure_ascii=False))
    return before, data


def check_http_port(port):
    lines = run("ss", "-Hln", "sport", "=", f":{port}", capture=True)
    must(not lines, f"Порт {port} занят")
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", port))


def ensure_packages(existing):
    packages = []
    dotnet = pathlib.Path("/usr/bin/dotnet")
    if not dotnet.exists() or not re.search(r"^Microsoft.AspNetCore.App 10\.", run(dotnet, "--list-runtimes", capture=True), re.M):
        packages.append("aspnetcore-runtime-10.0")
    if not existing:
        packages.append("postgresql-16")
    if not packages:
        return
    env = dict(os.environ, DEBIAN_FRONTEND="noninteractive", NEEDRESTART_MODE="l")
    run("apt-get", "update", env=env, timeout=300)
    args = ("apt-get", "--no-install-recommends", "install", *packages)
    plan = run(*args, "--simulate", capture=True, env=env)
    must(not re.search(r"^(?:Remv |Inst \S+ \[)", plan, re.M),
         "Установка требует обновления или удаления общих пакетов")
    run(*args, "-y", env=env, timeout=900)


def hba_path(data):
    path = pathlib.Path(pg(data, "SHOW hba_file;"))
    expected = pathlib.Path("/etc/postgresql/16") / data["pg_cluster"] / "pg_hba.conf"
    info = path.lstat()
    must(path == expected and stat.S_ISREG(info.st_mode) and
         info.st_uid in (0, account("postgres").pw_uid) and not info.st_mode & 0o022,
         "Неподдерживаемый путь или права pg_hba.conf")
    return path


def verify_hba(data):
    path = hba_path(data)
    must(path.read_text().startswith(HBA), "Изменились защитные правила ftm_app в pg_hba.conf")
    must(pg(data, "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;") == "0",
         "Ошибка в правилах pg_hba.conf")


def ensure_hba(data):
    path = hba_path(data)
    old = path.read_bytes()
    info = path.stat()
    options = dict(mode=stat.S_IMODE(info.st_mode), owner=(info.st_uid, info.st_gid))
    atomic(path, HBA.encode() + old, **options)
    try:
        verify_hba(data)
        must(pg(data, "SELECT pg_reload_conf();") == "t", "Не удалось перечитать pg_hba.conf")
    except Exception:
        atomic(path, old, **options)
        raise


def create_database(config, data):
    password = config["pg_password"]
    salt = secrets.token_bytes(16)
    salted = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 4096)
    client = hmac.digest(salted, b"Client Key", "sha256")
    stored = hashlib.sha256(client).digest()
    server = hmac.digest(salted, b"Server Key", "sha256")
    salt64, stored64, server64 = (base64.b64encode(value).decode() for value in (salt, stored, server))
    verifier = f"SCRAM-SHA-256$4096:{salt64}${stored64}:{server64}"
    pg(data, "SET password_encryption = 'scram-sha-256';"
       f"CREATE ROLE {ROLE} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD '{verifier}';")
    data["pg_role_oid"] = int(role_identity(data))
    save(data)
    pg(data, f"CREATE DATABASE {DB} OWNER {ROLE} TEMPLATE template0;")
    pg(data, f"REVOKE ALL ON DATABASE {DB} FROM PUBLIC;")
    data["pg_database_oid"] = int(db_identity(data).split(":")[0])
    save(data)
    test_connections(data, password)


def test_connections(data, password):
    env = dict(os.environ, PGPASSWORD=password, PGCONNECT_TIMEOUT="5")
    query = ("/usr/lib/postgresql/16/bin/psql", "-XAtw", "-h", "127.0.0.1", "-p", str(data["pg_port"]),
             "-U", ROLE)
    run(*query, "-d", DB, "-c", "BEGIN; CREATE TABLE ftm_permission_check(i int); ROLLBACK;",
        env=env, capture=True)
    foreign = subprocess.run([*query, "-d", "postgres", "-c", "SELECT 1;"],
                             env=env, capture_output=True, timeout=10)
    must(foreign.returncode != 0, "Роль бота может подключиться к чужой БД")


def service_environment(config, data):
    return (
        f"ASPNETCORE_URLS=http://127.0.0.1:{data['http_port']}\n"
        "ASPNETCORE_ENVIRONMENT=Production\nTZ=Europe/Moscow\n"
        f"ConnectionStrings__DefaultConnection=\"Host=127.0.0.1;Port={data['pg_port']};"
        f"Database={DB};Username={ROLE};Password={config['pg_password']}\"\n"
        f"Bot__BotToken={config['telegram_token']}\nBot__ChatUrl={config['chat_url']}\n"
        f"Logging__FilePath={LOG}/family-task-manager-.log\n"
    )


def provision(config, check_only):
    before, existing = preflight(config)
    if check_only:
        return
    key = public_key(config["release_public_key"])
    if exists(MANIFEST):
        data = installation("installed")
        must(root_path(CONF / "host.env", mode=0o600).read_text() == service_environment(config, data),
             "Конфигурация существующей установки отличается; требуется отдельная ротация")
        must(root_path(RELEASE_HOME / ".ssh/authorized_keys", mode=0o644).read_text() == release_key(key),
             "Ключ выпуска отличается; требуется отдельная ротация")
        must(before["pids"] == baseline(config["neighbors"])["pids"], "Соседняя служба перезапустилась")
        return
    ensure_packages(existing)
    data = cluster(run("pg_lsclusters", "-h", capture=True).splitlines())
    must(data and (not existing or existing == data), "Изменился исходный кластер PostgreSQL")
    check_cluster(data)
    must(not db_identity(data) and not role_identity(data) and NAME not in hba_path(data).read_text(),
         "Имя БД, роли или правило pg_hba уже заняты")
    STATE.mkdir(mode=0o700)
    data.update(application=NAME, state="provisioning", http_port=config["http_port"],
                pg_cluster_created=existing is None, hostname=socket.getfqdn(), baseline=before,
                pg_system_identifier=pg(data, "SELECT system_identifier FROM pg_control_system();"))
    save(data)
    ensure_hba(data)
    create_database(config, data)
    run("useradd", "--system", "--user-group", "--no-create-home", "--home-dir", str(APP),
        "--shell", "/usr/sbin/nologin", NAME)
    run("useradd", "--system", "--user-group", "--no-create-home", "--home-dir", str(RELEASE_HOME),
        "--shell", "/bin/sh", RELEASE_USER)
    user = account(NAME)
    data.update(app_uid=user.pw_uid, app_gid=user.pw_gid, release_uid=account(RELEASE_USER).pw_uid)
    for path in (APP, APP / "releases", LIB, RELEASE_HOME, RELEASE_HOME / ".ssh"):
        path.mkdir(mode=0o755)
    CONF.mkdir(mode=0o700)
    LOG.mkdir(mode=0o750)
    os.chown(LOG, user.pw_uid, user.pw_gid)
    environment = service_environment(config, data)
    atomic(CONF / "host.env", environment)
    data["environment_sha256"] = hashlib.sha256(environment.encode()).hexdigest()
    atomic(RELEASE_HOME / ".ssh/authorized_keys", release_key(key), mode=0o644)
    atomic(ADMISSION, "")
    data["files"] = {}
    for destination, (filename, mode) in FILES.items():
        payload = (SOURCE / filename).read_bytes()
        if destination == UNIT / (NAME + ".service"):
            paths = " ".join(before["private_paths"])
            payload = payload.replace(b"ReadWritePaths=", f"InaccessiblePaths={paths}\nReadWritePaths=".encode())
        atomic(destination, payload, mode=mode)
        data["files"][str(destination)] = hashlib.sha256(payload).hexdigest()
    run("visudo", "-cf", SUDOERS, capture=True)
    run("systemctl", "daemon-reload")
    verify_unit()
    must(before["pids"] == baseline(config["neighbors"])["pids"], "Соседняя служба перезапустилась")
    data["state"] = "installed"
    save(data)
    print("FTM_PROVISIONED")


def release_key(key):
    return f'command="{LIB}/release-access",restrict {key}\n'
