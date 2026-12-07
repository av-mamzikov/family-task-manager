"""Минимальный Telegram API для проверки запуска на изолированном стенде."""

import json
import ssl
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


BOT = {"id": 123456789, "is_bot": True, "first_name": "Fixture", "username": "CiFixtureBot"}
updates = []
replies = []
timeline_lock = threading.Lock()
confirmed_offset = 0


class TelegramFixture(BaseHTTPRequestHandler):
    def do_GET(self):
        global confirmed_offset
        path = urlsplit(self.path).path
        length = int(self.headers.get("Content-Length", 0))
        args = json.loads(self.rfile.read(length)) if length else {}
        if path == "/fixture/update" and self.command == "POST":
            with timeline_lock:
                updates.append({**args, "update_id": len(updates) + 1})
            self.reply(True)
            return
        if path == "/fixture/replies" and self.command == "GET":
            with timeline_lock:
                result = list(replies)
            self.reply(result)
            return

        method = path.rsplit("/", 1)[-1].lower()
        if method == "getme":
            result = BOT
        elif method == "getupdates":
            time.sleep(0.2)
            offset = args.get("offset", 0)
            with timeline_lock:
                confirmed_offset = max(offset, confirmed_offset)
                result = [update for update in updates if offset >= 0 and update["update_id"] >= confirmed_offset]
        elif method in {"sendmessage", "editmessagetext"}:
            with timeline_lock:
                result = {
                    "message_id": args.get("message_id", len(replies) + 1000),
                    "date": int(time.time()),
                    "chat": {"id": int(args["chat_id"]), "type": "private"},
                    "from": BOT,
                    "text": args["text"],
                }
                markup = args.get("reply_markup", {})
                if "inline_keyboard" in markup:
                    result["reply_markup"] = markup
                replies.append(result)
        elif method in {"answercallbackquery", "deletemessage", "deletewebhook"}:
            result = True
        else:
            print(f"Неожиданный метод Telegram API: {method}", flush=True)
            self.send_error(404)
            return
        self.reply(result)

    def reply(self, result):
        payload = json.dumps({"ok": True, "result": result}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        try:
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
            pass  # Остановка Host прерывает текущий long poll.

    do_POST = do_GET

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", 443), TelegramFixture)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain("/fixture/cert.pem", "/fixture/key.pem")
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    server.serve_forever()
