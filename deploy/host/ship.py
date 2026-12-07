import hashlib
import pathlib
import re
import subprocess
import sys

from common import DIGEST, SHA


host, port, identity, known_hosts, archive, sha, digest = sys.argv[1:]
if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}", host):
    sys.exit("Укажите имя хоста или IPv4")
if not re.fullmatch(r"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
    sys.exit("Некорректный порт SSH")
if not SHA.fullmatch(sha) or not DIGEST.fullmatch(digest):
    sys.exit("Некорректный SHA или SHA256")
with pathlib.Path(archive).open("rb") as stream:
    if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
        sys.exit("Архив не совпадает с утверждённым SHA256")
    stream.seek(0)
    subprocess.run([
        "/usr/bin/ssh", "-F", "/dev/null", "-T", "-p", port, "-l", "ftm-release",
        "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "IdentitiesOnly=yes",
        "-o", "UpdateHostKeys=no", "-o", "GlobalKnownHostsFile=/dev/null",
        "-o", f"UserKnownHostsFile={known_hosts}", "-o", "ConnectTimeout=15",
        "-i", identity, "--", host, f"deploy {sha} {digest}",
    ], check=True, stdin=stream, timeout=1650)
