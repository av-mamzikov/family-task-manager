# 🏠 Family Task Manager

[![Tests](https://github.com/av-mamzikov/family-task-manager/actions/workflows/tests.yml/badge.svg)](https://github.com/av-mamzikov/family-task-manager/actions/workflows/tests.yml)
[![Docker Preview](https://github.com/av-mamzikov/family-task-manager/actions/workflows/deploy-registry.yml/badge.svg)](https://github.com/av-mamzikov/family-task-manager/actions/workflows/deploy-registry.yml)

**Семейный менеджер дел** — Telegram-бот для управления домашними задачами с элементами геймификации.

## 📋 Описание

Family Task Manager помогает семьям организовать выполнение домашних дел через мотивацию детей с помощью отображения
настроения питомцев, системы очков и лидерборда. Приложение позволяет:

- 🎯 Управлять разовыми и периодическими задачами
- 🐾 Заботиться о питомцах (настроение зависит от выполнения задач)
- ⭐ Зарабатывать очки за выполнение задач
- 📊 Отслеживать прогресс через лидерборд и статистику
- 👨‍👩‍👧‍👦 Работать в контексте нескольких семей с разными ролями

## 🎮 Основные возможности

### Для семьи

- Создание и управление семьями
- Приглашение участников с разными ролями (Админ, Взрослый, Ребёнок)
- Настройка часового пояса и параметров лидерборда

### Задачи

- **Разовые задачи** — выполняются один раз
- **Периодические задачи** — создаются автоматически по расписанию (Quartz Cron)
- Привязка задач к спотам (объектам ответственности)
- Шкала сложности задач 1–4 ⭐ через `TaskPoints` (Easy/Medium/Hard/VeryHard)

### Споты (объекты ответственности)

- Питомцы (кот, собака, хомяк, попугай и др.)
- Домашние зоны (кухня, ванная, детская, прихожая)
- Техника и сервисы (стиральная машина, посудомойка, холодильник, финансы, документы)
- Динамическое «настроение» спота (для живых питомцев) в зависимости от выполнения задач
- Автоматическое создание рекомендованных задач при добавлении спота

### Геймификация

- Начисление очков за выполнение задач
- Лидерборд участников семьи
- Уведомления о достижениях и изменениях настроения питомцев

## 🏗️ Архитектура

Проект построен на основе **Clean Architecture** с **модульным монолитом**:

```
├── FamilyTaskManager.Core          # Доменная модель и бизнес-логика
├── FamilyTaskManager.UseCases      # Use Cases (Application Layer)
├── FamilyTaskManager.Infrastructure # EF Core, PostgreSQL, Email
├── FamilyTaskManager.Host          # 🎯 Модульный монолит (Bot + Worker)
│   ├── Modules/
│   │   ├── Bot/                    # Telegram Bot модуль
│   │   └── Worker/                 # Quartz Worker модуль
│   └── Program.cs                  # Единая точка входа
└── FamilyTaskManager.AspireHost    # .NET Aspire orchestration
```

### Технологический стек

- **.NET 10** — основной фреймворк
- **PostgreSQL 16** — основная база данных production
- **EF Core** — ORM
- **Telegram.Bot** — интеграция с Telegram
- **Quartz.NET** — планировщик задач
- **.NET Aspire** — оркестрация и мониторинг
- **FastEndpoints** — API endpoints
- **Serilog** — логирование

## 📚 Документация

### 🚀 Для начала работы

- [🖥️ Локальная разработка](docs/setup/LOCAL_DEVELOPMENT.md) — запуск проекта через AspireHost
- [Настройка Telegram бота](docs/TELEGRAM_BOT_SETUP.md) — создание и настройка бота

### 🖥️ Настройка production

На общем VPS бот работает одной службой systemd с локальной PostgreSQL 16. GitHub Actions проверяет артефакт .NET 10, оператор допускает его выпуск на VPS. Для PR Preview используется Docker на прежнем сервере.

- [Настройка VPS](docs/setup/VPS_SETUP.md) — первый выпуск, проверка, восстановление и снятие бота
- [Ключи и секреты](docs/setup/SECRETS_SETUP.md) — Ansible Vault, доступ GitHub Actions и ключ чтения копий
- [GitHub Actions и PR Preview](docs/setup/GITHUB_ACTIONS_SETUP.md) — проверки, допуск конкретного SHA и маршруты выпуска
- [Резервные копии на Windows](deploy/windows/README.md) — Яндекс Диск, офлайн-проверка и снятие задания

## 🤖 Telegram-бот

Family Task Manager доступен в Telegram как [@ChoreHeroesBot](https://t.me/ChoreHeroesBot)

## 📄 Лицензия

[Proprietary License](LICENSE) - Все права защищены

## 👨‍💻 Автор

- **Name**: Aleksandr Mamzikov
- **Email**: av.mamzikov@gmail.com
