"""教材用の「外部クラウドサービス」役（標準ライブラリだけで動く最小のHTTPサーバー）。

実在のクラウド事業者・API を模したものではない。連携キー（X-Link-Key ヘッダー）ごとに
権限（scopes）を決め、次の3つの操作だけを受け付ける。

- POST /v1/notify                    ：発行通知の受け付け（scope: notify:write）
- GET  /v1/datasets/partner-contacts ：架空の取引先・問い合わせ台帳の読み出し（scope: contacts:read）
- GET  /v1/admin/keys                ：連携キーの一覧（キーの値は返さない。scope: admin）

キーの一覧は CLOUD_KEYS_FILE（JSON）から要求のたびに読み直す。
"""
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEYS_FILE = os.environ.get("CLOUD_KEYS_FILE", "/srv/keys.json")
SERVICE_ID = "jusnity-redemption-cloud-mock"
MAX_BODY = 4096

# 架空データ（実在の企業・人物・口座ではない）
PARTNER_CONTACTS = [
    {"partner": "架空取引先A", "contact": "山田 太郎", "tel": "090-0000-0031",
     "mail": "taro.yamada@example.invalid", "bank": "架空銀行 サンプル支店 普通 0000001",
     "inquiry": "設備の点検日程について（架空）"},
    {"partner": "架空取引先B", "contact": "佐藤 花子", "tel": "090-0000-0032",
     "mail": "hanako.sato@example.invalid", "bank": "架空信用金庫 サンプル本店 当座 0000002",
     "inquiry": "請求書の送付先変更（架空）"},
]

_lock = threading.Lock()
_notifications: list[dict] = []


def load_keys() -> list[dict]:
    with open(KEYS_FILE, encoding="utf-8") as f:
        return json.load(f).get("keys", [])


def scopes_for(key: str):
    if not key:
        return None
    for entry in load_keys():
        if entry.get("key") == key and entry.get("active") is True:
            return set(entry.get("scopes") or [])
    return None


class Handler(BaseHTTPRequestHandler):
    server_version = "cloud-mock"
    sys_version = ""

    def log_message(self, fmt, *args):  # キーやパスを標準出力に残さない
        return

    def _send(self, code: int, obj) -> None:
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorize(self, need: str) -> bool:
        scopes = scopes_for(self.headers.get("X-Link-Key", "").strip())
        if scopes is None:
            self._send(401, {"error": "invalid_key"})
            return False
        if "*" not in scopes and need not in scopes:
            self._send(403, {"error": "insufficient_scope"})
            return False
        return True

    def do_GET(self):
        if self.path == "/health":
            self._send(200, {"status": "ok", "service": SERVICE_ID})
        elif self.path == "/v1/datasets/partner-contacts":
            if self._authorize("contacts:read"):
                self._send(200, {"items": PARTNER_CONTACTS})
        elif self.path == "/v1/admin/keys":
            if self._authorize("admin"):
                self._send(200, {"keys": [{"id": k.get("id"), "scopes": k.get("scopes"), "active": k.get("active")}
                                          for k in load_keys()]})
        else:
            self._send(404, {"error": "not_found"})

    def do_POST(self):
        if self.path != "/v1/notify":
            self._send(404, {"error": "not_found"})
            return
        if not self._authorize("notify:write"):
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length < 0 or length > MAX_BODY:
            self._send(413, {"error": "payload_too_large"})
            return
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._send(400, {"error": "invalid_json"})
            return
        with _lock:
            _notifications.append(payload)
            queued = len(_notifications)
        self._send(202, {"accepted": True, "queued": queued})


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8090), Handler).serve_forever()
