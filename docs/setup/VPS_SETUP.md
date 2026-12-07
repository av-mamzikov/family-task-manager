# Production на общем VPS

Бот работает одной службой `family-task-manager.service` на Ubuntu 24.04 x64 с ASP.NET Core Runtime 10 и локальной PostgreSQL 16. На первом запуске `ftm_prod` пуста. Host применяет EF-миграции и создаёт служебную схему Quartz. PR Preview остаётся на прежней Docker-цели.

## Согласование первого выпуска

Получите разрешение владельца на работы на VPS, переключение Telegram и первую активацию. До разрешения выполняйте только CI и проверки на одноразовых стендах. Согласуйте окно переключения и чат для приёмки. Зафиксируйте состояние обеих сред `subtitles`, свежесть мониторинга и последней копии, окно исходных метрик, а также номер успешного прогона `Tests`, SHA коммита и SHA256 архива.

Перед использованием production-токена закройте старые production-маршруты Docker и дождитесь завершения активных jobs. Остановите прежний poller, отключите его автозапуск и обновите токен через BotFather, отозвав старое значение. Если preview использует ту же учётную запись Telegram, выделите preview отдельного бота, перепроверьте его и только затем меняйте production-токен. Порядок проверки старых веток и перезапусков приведён в [инструкции GitHub Actions](GITHUB_ACTIONS_SETUP.md).

## Подготовка после разрешения владельца

1. Скопируйте [пример inventory](../../deploy/ansible/inventory.example.yml) в закрытый каталог оператора. Укажите адрес VPS, SSH-пользователя, свободный HTTP-порт на loopback, реальные unit и URL обеих сред соседа, его таймеры, пути закрытых ресурсов и команду проверки свежести мониторинга. Подтвердите SSH host key по доверенному каналу.
2. Заполните файлы Ansible Vault по [инструкции по секретам](SECRETS_SETUP.md). Подключайтесь к хосту учётной записью оператора с `become`. Убедитесь, что на сервере доступна действующая блокировка общих операций `/usr/local/lib/transcript/host-lock`. Пакеты и кластер обслуживает администратор хоста. Скрипты из каталога `scripts/` для общего хоста не подходят.
3. Проверьте конфигурацию и исходное состояние, затем запустите подготовку. Проверочный запуск обращается к VPS и сверяет имя бота через `getMe`. При конфликте порта или владельца, несовместимом кластере, нехватке памяти или места, проблеме с Telegram либо блокировкой остановитесь и согласуйте решение с владельцем.

```bash
ansible-playbook -i /path/to/inventory.yml deploy/ansible/provision.yml \
  --ask-vault-pass -e @/path/to/ftm-vault.yml -e '{"ftm_preflight_only":true}'
ansible-playbook -i /path/to/inventory.yml deploy/ansible/provision.yml \
  --ask-vault-pass -e @/path/to/ftm-vault.yml
ansible-playbook -i /path/to/inventory.yml deploy/ansible/backup.yml \
  --ask-vault-pass -e @/path/to/ftm-vault.yml
```

Проверьте результат `provision.yml` по обоим окружениям соседа. Старые PID, URL, таймеры и свежесть мониторинга должны сохраниться. Манифест `/var/lib/family-task-manager/installation.json` фиксирует владельцев и идентификаторы базы и кластера. База `ftm_prod`, роль `ftm_app` и HTTP-порт доступны локально. Секреты службы хранятся в закрытом `/etc/family-task-manager/host.env`. По умолчанию `backup.yml` настраивает чтение архивов. Таймеры включаются отдельным запуском после принятой активации.

## Первый выпуск и приёмка

Запустите ручной `Release production` для проверенного SHA ветки `main` по [инструкции GitHub Actions](GITHUB_ACTIONS_SETUP.md). По результату этапа `select` допустите ровно согласованные SHA и SHA256 на VPS и одобрите ожидающее выполнение в GitHub Environment. После активации проверьте службу и её HTTP-ответ на порту из inventory.

```bash
systemctl is-active family-task-manager.service
curl --fail http://127.0.0.1:18917/health
journalctl -u family-task-manager.service --since today
```

Проверьте, что EF применил миграции и создались 11 таблиц Quartz. В согласованном чате выполните `/start`, создайте контрольную семью и задачу, дождитесь одного ожидаемого напоминания. Перезапустите службу в согласованное окно и проверьте сохранность задачи и расписания. HTTP-проверка подтверждает ответ процесса. Приёмку завершает сценарий в Telegram. Если во время переключения команды накопились в очереди Telegram, отправьте проверочную команду ещё раз после старта.

Включите таймеры после успешной активации и сделайте первую контрольную копию.

```bash
ansible-playbook -i /path/to/inventory.yml deploy/ansible/backup.yml \
  --ask-vault-pass -e @/path/to/ftm-vault.yml -e '{"ftm_backup_enable_timer":true}'
sudo systemctl start family-task-manager-backup.service
sudo /usr/local/lib/family-task-manager/backup --check-freshness
systemctl list-timers 'family-task-manager-backup*'
```

Таймер копирования работает ежедневно в 05:40 по Екатеринбургу. Проверка свежести запускается ежечасно и сообщает ошибку, если за 26 часов нет исправной копии. Для диагностики используйте журналы `family-task-manager-backup.service` и `family-task-manager-backup-freshness.service`. Снимки `ftm-prod-…` с `database.dump` и `manifest.json` публикуются вместе и хранятся семь дней в `/var/backups/family-task-manager/`. Компьютер владельца хранит проверенные пары 30 суток. [Настройка Windows и проверка Яндекс Диска](../../deploy/windows/README.md)

За первые сутки зафиксируйте запуск таймера и первую проверенную локальную копию. Через неделю сравните с исходной неделей доступную память, пятиминутную загрузку CPU и свободное место корневого диска. Отдельно запишите расход службы и PostgreSQL в спокойном режиме, во время напоминания и дампа. При доступной памяти ниже 400 МиБ в течение 15 минут, OOM или деградации `subtitles` остановите Host бота, сохранив данные, и проверьте состояние обеих сред соседа. Первый выпуск, приёмка, первые сутки и недельный замер требуют фактических свидетельств. Для отчёта достаточно ссылок на CI и метрики, SHA, даты и результатов без токенов, дампов и сообщений семьи.

## Повторный выпуск и сбой

Перед сменой существующего релиза выпуск проверяет свежесть предыдущего снимка и создаёт предрелизный дамп при остановленном Host. При сбое до запуска миграций возвращается предыдущая версия. Если кандидат уже мог изменить схему, systemd останавливает его и блокирует повторные запуски, включая reboot. Используйте журнал службы и сравните историю EF, таблицы и расписания Quartz со снимком. Обычная публикация новых снимков приостановлена до решения по схеме, а свежесть уже готовых копий можно проверить.

После проверки совместимости предыдущего установленного SHA оператор может вернуть его. Для исправления вперёд выберите новый проверенный артефакт из `main` и отдельно подтвердите допуск с учётом состояния БД.

```bash
approved_sha='ПОЛНЫЙ_SHA_ПРОВЕРЕННОГО_СОВМЕСТИМОГО_РЕЛИЗА'
sudo /usr/local/lib/family-task-manager/ftm-admin recover \
  "$approved_sha" "SCHEMA COMPATIBLE $approved_sha"

candidate_sha='ПОЛНЫЙ_SHA_ПРОВЕРЕННОГО_КАНДИДАТА'
candidate_digest='SHA256_АРТЕФАКТА'
sudo /usr/local/lib/family-task-manager/ftm-admin admit-recovery \
  "$candidate_sha" "$candidate_digest" "SCHEMA REVIEWED FOR $candidate_sha"
```

Восстановление с потерей записей после момента снимка требует решения владельца. Сначала восстановите снимок в отдельной БД и сравните результат.

## Офлайн-восстановление

До первого выпуска восстановите два контрольных снимка, с синтетическими семьёй и задачей и с пустой прикладной базой. Исходный сервер при репетиции недоступен. Перенесите закреплённый каталог снимка с компьютера владельца на контроллер Ansible и сверяйте SHA256 с `manifest.json`. Для Ansible укажите группу `family_task_manager_restore` с изолированной PostgreSQL 16 на Unix-сокете и `127.0.0.1`, с локальной аутентификацией SCRAM. Целевой кластер не содержит `ftm_prod`. Имена целевой БД и роли должны быть свободны и начинаться с `ftm_restore_`.

```bash
ansible-playbook -i /path/to/recovery-inventory.yml deploy/ansible/restore.yml \
  -e ftm_restore_snapshot="$isolated_snapshot_dir" \
  -e ftm_restore_database=ftm_restore_rehearsal \
  -e ftm_restore_role=ftm_restore_rehearsal \
  -e ftm_restore_pg_port=5432
```

Восстановление создаёт отдельную БД и роль. По завершении вход для роли закрыт. В SQL сверяйте строки в `"Families"` и `"TaskInstances"`, историю `"__EFMigrationsHistory"`, таблицы Quartz и ожидаемые триггеры в `qrtz_triggers` с состоянием на дату снимка. Для пустого снимка проверьте наличие служебной схемы и отсутствие прикладных записей. Сам playbook запускает только PostgreSQL-команды. Для репетиции совместимого релиза из `release_sha` заблокируйте исходящие сообщения реальным получателям до старта Host, включая outbox. Синтетический тестовый бот и тестовый чат должны быть отдельными от production и preview.

## Снятие бота

Закройте допуск новых релизов и дождитесь завершения активного выпуска. Отключите Windows-задачу бота по [инструкции владельца](../../deploy/windows/README.md). При недоступном ПК отзовите доступ чтения на сервере при снятии и завершите удаление задания после возвращения ПК в сеть.

```bash
sudo /usr/local/lib/family-task-manager/ftm-admin deny
ansible-playbook -i /path/to/inventory.yml deploy/ansible/uninstall.yml
```

Обычное снятие удаляет ресурсы службы, её журналы и ключи, сохраняет `ftm_prod`, роль с `NOLOGIN`, серверные и локальные архивы. После него удалите выделенный production-ключ из GitHub Environment и отключите маршруты выпуска. Проверьте соседние службы, таймеры и свежесть мониторинга.

Удаление данных оформляется отдельным решением и отдельным запуском. Предварительно подготовьте финальный снимок и подтвердите восстановление. Подставьте имя хоста и кластера из манифеста установки и точный идентификатор восстановленного снимка. Для удаления БД укажите `ftm_purge_database` и `ftm_verified_snapshot`. Для отдельного удаления серверных архивов укажите `ftm_purge_archives`. Общий кластер и его пакеты остаются в ведении администратора.

```yaml
# db-purge.yml
ftm_purge_database: "DELETE HOSTNAME 16/CLUSTER ftm_prod"
ftm_verified_snapshot: "SNAPSHOT_ID"
```

```yaml
# archive-purge.yml
ftm_purge_archives: "DELETE HOSTNAME /var/backups/family-task-manager"
```

```bash
ansible-playbook -i /path/to/inventory.yml deploy/ansible/uninstall.yml -e @/path/to/db-purge.yml
ansible-playbook -i /path/to/inventory.yml deploy/ansible/uninstall.yml -e @/path/to/archive-purge.yml
```

Очистка каталога Яндекс Диска выполняется отдельно, после подтверждения `DELETE FROM YANDEX DISK <точный абсолютный путь>`. Клиент распространит удаление файлов бота в облако. [Снятие Windows-задачи и удаление копий](../../deploy/windows/README.md)
