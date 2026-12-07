# Развёртывание семейного бота на VPS mvp01

[OpenSpec change для задачи № 17](../../openspec/changes/deploy-bot-on-shared-vps/proposal.md) содержит план выпуска на текущий VPS, порядок восстановления и отдельного снятия бота с эксплуатации.

- [Технический план и последовательность развёртывания](../../openspec/changes/deploy-bot-on-shared-vps/design.md)
- [Задачи реализации и проверки](../../openspec/changes/deploy-bot-on-shared-vps/tasks.md)
- [Требования к выпуску и удалению](../../openspec/changes/deploy-bot-on-shared-vps/specs/bot-production-deployment/spec.md)
- [Требования к бэкапам и восстановлению](../../openspec/changes/deploy-bot-on-shared-vps/specs/bot-backup-recovery/spec.md)

Дампы хранятся семь дней на VPS и 30 суток в отдельной папке бота на Яндекс Диске компьютера владельца. Закреплённые дамп и манифест позволяют проверить и восстановить данные при недоступном сервере.
