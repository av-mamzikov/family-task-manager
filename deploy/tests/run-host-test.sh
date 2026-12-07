#!/bin/bash
set -euo pipefail

archive=${1:?Укажите путь к проверенному архиву Host}
image=${FTM_TEST_IMAGE:-ftm-task17-staging:current}
fixture="ftm-task17-fixture-$RANDOM-$$"
backup_fixture="$fixture-backup"
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"

cleanup() {
    if [[ $1 != 0 ]]; then
        docker exec "$fixture" journalctl --no-pager -n 120 -u family-task-manager \
            -u family-task-manager-release -u ssh || true
    fi
    docker rm --force --volumes "$fixture" "$backup_fixture" >/dev/null 2>&1 || true
}
trap 'cleanup $?' EXIT

boot() {
    for _ in {1..60}; do
        state="$(docker exec "$1" systemctl is-system-running 2>/dev/null || true)"
        if [[ $state == running || $state == degraded ]]; then return 0; fi
        sleep 1
    done
    return 1
}

docker run -d --name "$fixture" --network none --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock "$image" >/dev/null
boot "$fixture"
docker exec "$fixture" mkdir -p /workspace/tests /fixture
docker cp "$root/deploy" "$fixture:/workspace/deploy"
docker cp "$root/tests/deployment" "$fixture:/workspace/tests/deployment"
docker cp "$archive" "$fixture:/fixture/input.tar.gz"
docker exec "$fixture" bash /workspace/deploy/tests/test-host.sh exercise
docker restart "$fixture" >/dev/null
boot "$fixture"
docker exec "$fixture" bash /workspace/deploy/tests/test-host.sh recover

docker run -d --name "$backup_fixture" --network none --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock --tmpfs /var/backups:size=2m "$image" >/dev/null
boot "$backup_fixture"
docker exec "$backup_fixture" mkdir /workspace
docker cp "$root/deploy" "$backup_fixture:/workspace/deploy"
docker exec -e FTM_TEST_BACKUP_SYSTEMD=1 -e FTM_TEST_BACKUP_DISK_FULL=1 "$backup_fixture" \
    bash /workspace/deploy/tests/test_server_backup.sh
