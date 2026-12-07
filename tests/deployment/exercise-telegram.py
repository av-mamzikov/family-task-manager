"""Синтетическая семья и задача через запущенный Telegram-бот."""

import json
import ssl
import sys
import time
from urllib.request import Request, urlopen


USER = {"id": 900001, "is_bot": False, "first_name": "Стенд"}
CHAT = {"id": USER["id"], "type": "private"}
TLS = ssl.create_default_context(cafile="/fixture/cert.pem")
BASE_URL = "https://api.telegram.org/fixture/"


def get_replies():
    with urlopen(f"{BASE_URL}replies", context=TLS, timeout=3) as response:
        return json.load(response)["result"]


def matching_reply(cursor, predicate, expected, timeout=12):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        for reply in get_replies()[cursor:]:
            if reply["chat"] == CHAT and predicate(reply):
                return reply
        time.sleep(0.2)
    tail = [reply["text"] for reply in get_replies()[cursor:]]
    raise AssertionError(f"Не получен ответ {expected!r}. Получены {tail!r}")


def step(update, predicate, expected):
    cursor = len(get_replies())
    request = Request(f"{BASE_URL}update", json.dumps(update).encode("utf-8"), {"Content-Type": "application/json"})
    with urlopen(request, context=TLS, timeout=3) as response:
        assert json.load(response)["result"]
    return matching_reply(cursor, predicate, expected)


def keyboard(message):
    return [button for row in message.get("reply_markup", {}).get("inline_keyboard", []) for button in row]


def button_matches(message, label):
    return [button for button in keyboard(message) if label in button["text"] and "callback_data" in button]


def text_update(message_id, message):
    return {"message": {"message_id": message_id, "date": int(time.time()), "chat": CHAT, "from": USER, **message}}


def type_text(message_id, text, expect_text):
    return step(text_update(message_id, {"text": text}), lambda reply: expect_text in reply["text"], expect_text)


def click(message, label, expect_text=None, expect_button=None):
    button = button_matches(message, label)[0]
    update = {"callback_query": {
        "id": f"fixture-{time.monotonic_ns()}", "from": USER, "message": message,
        "chat_instance": "fixture", "data": button["callback_data"],
    }}
    if expect_button:
        return step(update, lambda reply: button_matches(reply, expect_button), expect_button)
    return step(update, lambda reply: expect_text in reply["text"], expect_text)


def create_family_and_task():
    welcome = type_text(1, "/start", "Добро пожаловать")
    click(welcome, "Создать семью", expect_text="Введите название семьи")
    timezone = type_text(2, "Стендовая семья", "Выберите способ определения временной зоны")
    click(timezone, "по геолокации", expect_text="геолокаци")
    step(text_update(3, {"location": {"latitude": 55.7558, "longitude": 37.6173}}),
         lambda reply: "Главное меню" in reply["text"], "Главное меню")

    spots = step(text_update(4, {"text": "🧩 Споты"}),
                 lambda reply: button_matches(reply, "Создать спота"), "Создать спота")
    spot_types = click(spots, "Создать спота", expect_button="Собака")
    click(spot_types, "Собака", expect_text="Введите имя")
    type_text(5, "Стендовый пёс", "успешно создан")
    spots = step(text_update(6, {"text": "🧩 Споты"}),
                 lambda reply: button_matches(reply, "Стендовый пёс"), "Стендовый пёс")
    spot = click(spots, "Стендовый пёс", expect_button="Шаблоны задач")
    templates = click(spot, "Шаблоны задач", expect_text="Шаблоны")
    template = click(templates, keyboard(templates)[0]["text"], expect_button="Создать задачу сейчас")
    click(template, "Создать задачу сейчас", expect_text="Задача создана")
    tasks = step(text_update(7, {"text": "✅ Мои миссии"}),
                 lambda reply: button_matches(reply, "✋"), "кнопка принятия миссии")
    click(tasks, "✋", expect_text="Миссия выполняется")


def assert_reminder(title):
    def is_reminder(reply):
        return "Личное напоминание герою миссии" in reply["text"] and title in reply["text"]

    matching_reply(0, is_reminder, "личное напоминание", timeout=110)
    assert sum(is_reminder(reply) for reply in get_replies() if reply["chat"] == CHAT) == 1


if __name__ == "__main__":
    if len(sys.argv) > 1:
        assert_reminder(sys.argv[1])
    else:
        create_family_and_task()
