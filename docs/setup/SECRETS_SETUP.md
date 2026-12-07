# Ключи и секреты выпуска

## Production Environment

В `Settings → Environments` создайте `family-task-manager-production`, ограничьте выпуск веткой `main` и настройте согласование владельцем. Добавьте ключи выпуска только в этот Environment.

| Имя | Значение |
|---|---|
| `FTM_RELEASE_HOST` | Адрес общего VPS для выпуска. |
| `FTM_RELEASE_KEY` | Приватный SSH-ключ выделенного пользователя `ftm-release` для GitHub Actions. Соответствующий открытый ключ передаётся оператором в Ansible Vault. |
| `FTM_RELEASE_KNOWN_HOSTS` | Проверенная запись ключа VPS в формате OpenSSH `known_hosts`. Для порта, отличного от 22, используйте хост в формате `[имя-хоста]:порт`. |
| `FTM_RELEASE_PORT` | Необязательная переменная Environment. Без неё SSH использует 22. |

Оператор сверяет отпечаток ключа хоста по доверенному каналу перед сохранением. Открытый ключ `ftm-release` на сервере привязан к команде приёма релиза. Выделенный ключ CI и ключ оператора хранятся отдельно. У PR и Docker Preview отсутствует доступ к этому Environment. [Порядок допуска выпуска](GITHUB_ACTIONS_SETUP.md)

## Данные оператора

Храните параметры в зашифрованном Ansible Vault за пределами репозитория. При создании первого production-подключения дождитесь разрешения владельца и завершите переключение со старого poller. [Порядок подготовки VPS](VPS_SETUP.md)

| Параметр playbook | Источник |
|---|---|
| `ftm_release_public_key` | Открытый ключ `ftm-release`. |
| `ftm_pg_password` | Пароль отдельной роли PostgreSQL `ftm_app`. |
| `ftm_telegram_token` | Действующий production-токен, полученный у BotFather после отзыва старого токена. |
| `ftm_telegram_username` | Имя этого бота без `@`. Provisioning сверяет его через `getMe`. |
| `ftm_chat_url` | Действующая HTTPS-ссылка на чат бота. |
| `ftm_backup_public_key` | Отдельный открытый ключ Ed25519 для `ftm-backup` на компьютере владельца. |

Пароль БД и production-токен передаются подготовке хоста через Vault и хранятся в закрытом `/etc/family-task-manager/host.env`. Они не требуются GitHub Actions. По завершении переключения удалите старые production-секреты репозитория `TELEGRAM_BOT_TOKEN`, `TELEGRAM_BOT_USERNAME`, `CHAT_URL`, `POSTGRES_USER` и `POSTGRES_PASSWORD` после проверки их использования. Отзыв старого токена через BotFather завершает переключение учётной записи Telegram.

Закрытый ключ пользователя `ftm-backup` остаётся у владельца Windows вне Яндекс Диска. Этот ключ предназначен для чтения завершённых архивов. Администратор передаёт владельцу проверенный ключ хоста для отдельного файла `known_hosts`. [Настройка Windows](../../deploy/windows/README.md)

## Секреты прежнего Docker Preview

| Имя | Значение |
|---|---|
| `VPS_HOST`, `VPS_USERNAME`, `VPS_SSH_KEY` | Адрес, учётная запись и ключ прежнего VPS для preview. |
| `REGISTRY_USERNAME`, `REGISTRY_PASSWORD` | Учётные данные registry прежней цели. |
| `PR_BOT_TOKEN`, `PR_BOT_USERNAME`, `PR_CHAT_URL` | Данные отдельного preview-бота и тестового чата. |
| `PR_POSTGRES_USER`, `PR_POSTGRES_PASSWORD` | Учётные данные PostgreSQL preview. |
| `DOCKERHUB_USERNAME`, `DOCKERHUB_PASSWORD` | Необязательные отдельные данные для скачивания публичных Docker-образов. |

При снятии production отзовите выделенные ключи выпуска и чтения. Во время настройки и проверки используйте имена секретов, SHA и отпечатки ключей. Избегайте вывода токенов, приватных ключей, паролей и содержимого архива в логи или отчёты.
