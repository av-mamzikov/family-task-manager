# Скрипты прежнего Docker-контура

`server-setup.sh`, `setup-registry.sh` и `init-vps.sh` относятся к первоначальной настройке отдельной Docker-машины. Они могут менять общие пакеты, настройки сервера и registry. Для уже работающего Docker Preview используйте его прежнюю цель и конфигурацию. [Выпуск Docker Preview](../docs/setup/GITHUB_ACTIONS_SETUP.md#docker-preview)

На общем VPS используйте playbook из `deploy/ansible/` после разрешения владельца. Бот работает одной службой systemd с собственной базой в локальной PostgreSQL 16. [Порядок production-выпуска](../docs/setup/VPS_SETUP.md)
