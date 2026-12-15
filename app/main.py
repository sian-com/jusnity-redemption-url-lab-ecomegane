"""教材用のポイント交換デモ（脆弱な main 構成）。

- 運用者API（/ops/...）：交換券の発行・一覧、緊急停止スイッチ
- 会員画面（/portal/）：緊急停止の対象になる画面
- 架空のギフト交換窓口（/gift/r/{token}）：交換用URLを受け取り、架空のギフトコードを返す

侵入口（公式発表で「ソフトウェアの脆弱性」とだけ書かれた部分）は再現しない。
攻撃者の読み取りは、教材用の運用者トークンで最初から一覧を読める前提に置き換えている。
"""
import hashlib
import hmac
import json
import os
import secrets
import urllib.request
from typing import Optional

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
OPS_TOKEN_SHA256 = os.environ["OPS_TOKEN_SHA256"]
PUBLIC_BASE_URL = os.environ.get("PUBLIC_BASE_URL", "http://127.0.0.1:25520").rstrip("/")
CLOUD_BASE_URL = os.environ.get("CLOUD_BASE_URL", "http://cloud:8090").rstrip("/")
CLOUD_LINK_KEY_FILE = os.environ.get("CLOUD_LINK_KEY_FILE", "/app/config/cloud_link.key")

SERVICE_ID = "jusnity-redemption-url-lab"
VARIANT = "vulnerable-main"

app = FastAPI(title="Point Redemption Demo", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def require_operator(authorization: Optional[str]) -> None:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    digest = hashlib.sha256(authorization.removeprefix("Bearer ").strip().encode("utf-8")).hexdigest()
    if not hmac.compare_digest(digest, OPS_TOKEN_SHA256):
        raise HTTPException(status_code=401, detail="authentication_required")


def load_cloud_key() -> str:
    with open(CLOUD_LINK_KEY_FILE, encoding="utf-8") as f:
        return f.read().strip()


def cloud_reachable() -> bool:
    try:
        with urllib.request.urlopen(f"{CLOUD_BASE_URL}/health", timeout=2) as r:
            return json.loads(r.read()).get("service") == "jusnity-redemption-cloud-mock"
    except Exception:
        return False


def notify_cloud(payload: dict) -> bool:
    # 発行通知を外部クラウド役へ送る（交換用URLは送らない）
    try:
        req = urllib.request.Request(
            f"{CLOUD_BASE_URL}/v1/notify",
            data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
            method="POST",
            headers={"Content-Type": "application/json", "X-Link-Key": load_cloud_key()},
        )
        with urllib.request.urlopen(req, timeout=3) as r:
            return 200 <= r.status < 300
    except Exception:
        return False


def new_gift_code() -> str:
    # 架空のギフトコード（実在の銘柄・形式ではない）
    return f"DEMO-GIFT-{secrets.token_hex(4).upper()}-{secrets.token_hex(4).upper()}"


class IssueRequest(BaseModel):
    member_ref: str = Field(pattern=r"^M-[0-9]{4}$")
    points: int = Field(ge=1, le=10000)


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM point_vouchers")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT,
            "vouchers_seeded": cnt, "cloud_reachable": cloud_reachable()}


@app.post("/ops/vouchers", status_code=201)
def issue_voucher(req: IssueRequest, authorization: Optional[str] = Header(default=None)):
    require_operator(authorization)
    token = "rv_" + secrets.token_urlsafe(24)
    redeem_url = f"{PUBLIC_BASE_URL}/gift/r/{token}"
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT 'PV-' || lpad(nextval('voucher_no_seq')::text, 6, '0') AS no")
        mgmt_no = cur.fetchone()["no"]
        # 弱点1（保管）：交換用URLの秘密部分とURLそのものを、読めばそのまま換金できる形で保管している
        cur.execute(
            "INSERT INTO point_vouchers (mgmt_no, member_ref, points, redeem_token, redeem_url) VALUES (%s, %s, %s, %s, %s)",
            (mgmt_no, req.member_ref, req.points, token, redeem_url),
        )
    notified = notify_cloud({"event": "voucher_issued", "mgmt_no": mgmt_no,
                             "member_ref": req.member_ref, "points": req.points})
    return {"mgmt_no": mgmt_no, "member_ref": req.member_ref, "points": req.points,
            "redeem_url": redeem_url, "notified": notified}


@app.get("/ops/vouchers")
def list_vouchers(authorization: Optional[str] = Header(default=None)):
    require_operator(authorization)
    with get_conn() as conn, conn.cursor() as cur:
        # 弱点1（保管）：一覧に交換用URLをそのまま載せている（読めた者がそのまま換金できる）
        cur.execute(
            "SELECT mgmt_no, member_ref, points, status, redeem_url, issued_at FROM point_vouchers ORDER BY mgmt_no"
        )
        rows = cur.fetchall()
    for r in rows:
        r["issued_at"] = r["issued_at"].isoformat()
    return {"count": len(rows), "items": rows}


@app.post("/ops/incident/lockdown")
def incident_lockdown(authorization: Optional[str] = Header(default=None)):
    require_operator(authorization)
    # 弱点2（失効）：会員画面を止めるだけで、発行済み・未交換の交換用URLは有効なまま残る
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("UPDATE system_flags SET portal_stopped = TRUE WHERE id = 1")
    return {"portal_stopped": True}


@app.get("/portal/", response_class=HTMLResponse)
def member_portal():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT portal_stopped FROM system_flags WHERE id = 1")
        stopped = cur.fetchone()["portal_stopped"]
    if stopped:
        return JSONResponse(status_code=503, content={"detail": "portal_stopped"})
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>会員ポイント画面（デモ）</title></head>"
        "<body><h1>会員ポイント画面（デモ）</h1><p>架空データの教材です。</p></body></html>"
    )


@app.get("/gift/r/{token}", response_class=HTMLResponse)
def gift_page(token: str):
    # 交換の確認画面（DB は引かない。交換は POST で行う）
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>ギフト交換（デモ）</title></head>"
        "<body><h1>架空のギフト交換窓口</h1><form method='post'><button type='submit'>交換する</button></form></body></html>"
    )


@app.post("/gift/r/{token}")
def redeem(token: str):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT mgmt_no, points, status FROM point_vouchers WHERE redeem_token = %s", (token,))
        voucher = cur.fetchone()
        if voucher is None:
            return JSONResponse(status_code=404, content={"detail": "voucher_not_found"})
        # 弱点2（失効）：交換済みかどうかしか見ず、失効・停止の状態を照合しない
        if voucher["status"] == "redeemed":
            return JSONResponse(status_code=409, content={"detail": "already_redeemed"})
        # 弱点3（急増）：一定時間あたりの交換件数を数えず、しきい値・警報・自動停止が無い
        cur.execute(
            "UPDATE point_vouchers SET status = 'redeemed', redeemed_at = NOW() WHERE mgmt_no = %s",
            (voucher["mgmt_no"],),
        )
        cur.execute("INSERT INTO redemptions (mgmt_no, points) VALUES (%s, %s)", (voucher["mgmt_no"], voucher["points"]))
    return {"status": "exchanged", "mgmt_no": voucher["mgmt_no"], "points": voucher["points"],
            "gift_code": new_gift_code()}
