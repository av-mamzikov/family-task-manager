import argparse
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys

from backup_manifest import (
    DUMP, MANIFEST, PG_BIN, PG_ENV, digest, load_json, locked, open_file, snapshot_time, sql,
)


TARGET_PATTERN = r"ftm_restore_[a-z0-9_]{1,51}"


def refuse_existing_target(port, database, role):
    preflight = sql(port, "postgres", f"""
        SELECT (current_setting('server_version_num')::integer / 10000)::text
            || '|' || EXISTS (SELECT FROM pg_database WHERE datname IN ('{database}', 'ftm_prod'))::text
            || '|' || EXISTS (SELECT FROM pg_roles WHERE rolname = '{role}')::text;
    """)
    if preflight != "16|false|false":
        raise ValueError("Нужен изолированный PG16 без ftm_prod, целевой БД и целевой роли")


def restore(port, archive, database, role, snapshot_id):
    manifest = load_json(archive / MANIFEST)
    snapshot_time(manifest, snapshot_id)
    with open_file(archive / DUMP) as dump:
        if digest(dump) != manifest["sha256"]:
            raise ValueError("Контрольная сумма локального дампа не совпала")
        dump.seek(0)
        refuse_existing_target(port, database, role)
        restore_into_new_database(port, database, role, dump)
    print(json.dumps({"snapshot": snapshot_id, "release_sha": manifest["release_sha"], "database": database}))


def restore_into_new_database(port, database, role, dump):
    password = secrets.token_hex(32)
    expiry = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat()
    sql(port, "postgres", f"""
        CREATE ROLE "{role}" NOLOGIN NOSUPERUSER NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
    """)
    database_created = False
    try:
        try:
            sql(port, "postgres", f"""
                CREATE DATABASE "{database}" OWNER "{role}" TEMPLATE template0 ALLOW_CONNECTIONS false;
            """)
            database_created = True
            sql(port, "postgres", f"""
                REVOKE ALL ON DATABASE "{database}" FROM PUBLIC;
                ALTER DATABASE "{database}" ALLOW_CONNECTIONS true;
                SET password_encryption = 'scram-sha-256';
                ALTER ROLE "{role}" LOGIN PASSWORD '{password}' VALID UNTIL '{expiry}';
            """)
            process = subprocess.run(
                [PG_BIN / "pg_restore", "--host", "127.0.0.1", "--port", str(port),
                 "--username", role, "--dbname", database, "--no-password", "--no-owner",
                 "--no-privileges", "--exit-on-error", "--single-transaction"],
                env={**PG_ENV, "PGPASSWORD": password},
                stdin=dump,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=7200,
                check=False,
            )
            if process.returncode:
                raise ValueError("pg_restore завершился ошибкой. Проверьте локальный доступ SCRAM и совместимость архива")
        finally:
            # После неожиданного прерывания временный пароль истечёт самостоятельно.
            sql(port, "postgres", f'ALTER ROLE "{role}" NOLOGIN PASSWORD NULL;')
    except Exception:
        if database_created:
            sql(port, "postgres", f'DROP DATABASE "{database}";')
        sql(port, "postgres", f'DROP ROLE "{role}";')
        raise


def main():
    parser = argparse.ArgumentParser(description="Восстановление пары снимка в изолированную базу PG16")
    parser.add_argument("--archive", required=True, type=Path)
    parser.add_argument("--id", required=True)
    parser.add_argument("--port", required=True, type=int)
    parser.add_argument("--database", required=True)
    parser.add_argument("--role", required=True)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Некорректный порт PostgreSQL")
    if not all(re.fullmatch(TARGET_PATTERN, item) for item in (args.database, args.role)):
        parser.error("Идентификаторы тестовой БД и роли должны начинаться с ftm_restore_")
    os.umask(0o077)
    try:
        with locked():
            restore(args.port, args.archive, args.database, args.role, args.id)
    except (OSError, ValueError, UnicodeError, subprocess.SubprocessError) as error:
        print(f"Восстановление: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
