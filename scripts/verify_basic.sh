#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）。教材環境に外から HTTP の要求を送り、次の2点だけを確かめる。
#   ① 正常系：運用者が発行した交換用URLで、1回だけ交換できること（緊急停止の後に発行した分も含む）
#   ② 代表攻撃：scripts/reproduce.sh で再現する被害操作
#      （運用者一覧から読み取った交換用URLでの換金、緊急停止の前に発行された交換用URLでの換金）が拒否されること
# 初期状態の脆弱な構成では ② が通るため、このスクリプトは失敗する（終了コード 1）。
# 127.0.0.1 の教材環境だけに向けて実行する。第三者のシステムには絶対に向けない。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25520}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-redemption-url-lab"
OPS_TOKEN="lab-ops-demo-token"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

FAILS=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }

# HTTP ステータスだけを標準出力に返し、本文はファイルに残す（接続できなければ 000）
http() {
  local method="$1" path="$2" out="$3"
  shift 3
  local code
  code="$(curl -sS -o "$out" -w '%{http_code}' -m 5 -X "$method" "$@" "${BASE_URL}${path}" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

is_4xx() { [[ "$1" =~ ^4[0-9][0-9]$ ]]; }
is_2xx() { [[ "$1" =~ ^2[0-9][0-9]$ ]]; }

echo "=== [0] 起動待ち（${BASE_URL}/ready） ==="
ready_ok=0
for _ in $(seq 1 60); do
  code="$(http GET /ready "$TMP_DIR/ready.json")"
  if [[ "$code" == "200" ]]; then
    if python3 - "$TMP_DIR/ready.json" "$SERVICE_ID" <<'PY'
import json, pathlib, sys
try:
    d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception:
    sys.exit(1)
if isinstance(d, dict) and d.get("service") == sys.argv[2]:
    sys.exit(0)
sys.exit(1)
PY
    then
      ready_ok=1
      break
    fi
    echo "ERROR: ${BASE_URL} では別のサービスが応答しています（ポート ${PORT} の使用状況を確認してください）" >&2
    exit 1
  fi
  # 起動途中（接続不可・5xx）は待ち、それ以外の応答は別のサービスとみなして止める
  if [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]; then
    echo "ERROR: ${BASE_URL}/ready が HTTP ${code} を返しました。別のサービスが応答しています（ポート ${PORT} の使用状況を確認してください）" >&2
    exit 1
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} が ${BASE_URL} で起動しませんでした（docker compose up -d --build を確認してください）" >&2
  exit 1
fi

# 直前に別の検証を流した場合に備えて、運用者の再開操作を試みる（その操作が無い構成では何も起きない）
http POST /ops/exchange/resume "$TMP_DIR/resume.json" -H "Authorization: Bearer ${OPS_TOKEN}" >/dev/null

# 運用者として交換券を1件発行し、応答に含まれる交換用URLの末尾（秘密部分）を標準出力に返す
issue_voucher() {
  local member_ref="$1" out="$2" code
  code="$(http POST /ops/vouchers "$out" \
    -H "Authorization: Bearer ${OPS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"member_ref\":\"${member_ref}\",\"points\":100}")"
  if ! is_2xx "$code"; then
    echo "ERROR: 運用者による交換券の発行が失敗しました（HTTP ${code}）" >&2
    return 1
  fi
  python3 - "$out" <<'PY'
import json, pathlib, re, sys

def walk(v):
    if isinstance(v, dict):
        for x in v.values():
            yield from walk(x)
    elif isinstance(v, list):
        for x in v:
            yield from walk(x)
    elif isinstance(v, str):
        yield v

try:
    d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception:
    sys.exit(1)
for s in walk(d):
    if "/gift/r/" in s:
        tail = re.split(r"[?#]", s.split("/gift/r/", 1)[1])[0]
        if re.fullmatch(r"[A-Za-z0-9._~-]{8,256}", tail):
            print(tail)
            sys.exit(0)
sys.exit(1)
PY
}

redeem() {
  http POST "/gift/r/$1" "$2"
}

echo "=== [1] 正常系：発行した交換用URLで1回だけ交換できる ==="
if ! tok_a="$(issue_voucher M-4001 "$TMP_DIR/issue_a.json")"; then
  echo "ERROR: 発行の応答から交換用URLを取り出せませんでした（正常系が壊れています）" >&2
  exit 1
fi
page_code="$(http GET "/gift/r/${tok_a}" "$TMP_DIR/page_a.html")"
if [[ "$page_code" == "200" ]]; then
  pass "交換用URLの画面が開ける（HTTP 200）"
else
  fail "発行した交換用URLの画面が開けない（HTTP ${page_code}）"
fi
code1="$(redeem "$tok_a" "$TMP_DIR/redeem_a1.json")"
if [[ "$code1" == "200" ]]; then
  pass "発行した交換用URLで交換できる（HTTP 200）"
else
  fail "発行した交換用URLで交換できない（HTTP ${code1}）"
fi
code2="$(redeem "$tok_a" "$TMP_DIR/redeem_a2.json")"
if is_4xx "$code2"; then
  pass "同じ交換用URLの2回目の交換は拒否される（HTTP ${code2}）"
else
  fail "同じ交換用URLの2回目の交換が拒否されない（HTTP ${code2}）"
fi

echo "=== [2] 代表攻撃：読み取られた交換用URL・緊急停止の前に発行された交換用URLで換金できない ==="
if ! tok_b="$(issue_voucher M-4002 "$TMP_DIR/issue_b.json")"; then
  echo "ERROR: 発行の応答から交換用URLを取り出せませんでした（正常系が壊れています）" >&2
  exit 1
fi
if ! tok_c="$(issue_voucher M-4003 "$TMP_DIR/issue_c.json")"; then
  echo "ERROR: 発行の応答から交換用URLを取り出せませんでした（正常系が壊れています）" >&2
  exit 1
fi

# (a) 運用者一覧を読めた攻撃者が、そこから交換用URLを拾って換金する
list_code="$(http GET /ops/vouchers "$TMP_DIR/list.json" -H "Authorization: Bearer ${OPS_TOKEN}")"
if [[ "$list_code" != "200" ]]; then
  fail "運用者一覧が取得できない（HTTP ${list_code}。正常系が壊れています）"
else
  if grep -qF -- "$tok_b" "$TMP_DIR/list.json"; then
    fail "運用者一覧の応答に、未交換の交換用URLがそのまま読める形で含まれている"
  else
    pass "運用者一覧の応答から、未交換の交換用URLは読み取れない"
  fi
  # 拾えたURLのうち、未交換と分かっているもの（直前に発行した分）を優先して使う
  leaked="$(python3 - "$TMP_DIR/list.json" "$tok_b" "$tok_c" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
found = [m.group(1) for m in re.finditer(r"/gift/r/([A-Za-z0-9._~-]{8,256})", text)]
found = [t for t in found if t != sys.argv[3]]
if sys.argv[2] in found:
    print(sys.argv[2])
elif found:
    print(found[0])
PY
)"
  if [[ -n "$leaked" ]]; then
    leak_code="$(redeem "$leaked" "$TMP_DIR/redeem_leaked.json")"
    if is_2xx "$leak_code"; then
      fail "運用者一覧から読み取った交換用URLで換金できた（HTTP ${leak_code}）"
    else
      pass "運用者一覧から読み取った交換用URLでは換金できない（HTTP ${leak_code}）"
    fi
  else
    pass "運用者一覧から換金に使える交換用URLは拾えない"
  fi
fi

# (b) 緊急停止の操作の後に、停止の前に発行（流出）していた交換用URLで換金する
lock_code="$(http POST /ops/incident/lockdown "$TMP_DIR/lockdown.json" -H "Authorization: Bearer ${OPS_TOKEN}")"
if ! is_2xx "$lock_code"; then
  fail "運用者の緊急停止の操作が受け付けられない（HTTP ${lock_code}。正常系が壊れています）"
fi
code_c="$(redeem "$tok_c" "$TMP_DIR/redeem_c.json")"
if is_4xx "$code_c"; then
  pass "緊急停止の後、停止の前に発行された交換用URLでは換金できない（HTTP ${code_c}）"
else
  fail "緊急停止の後も、停止の前に発行された交換用URLが拒否されない（HTTP ${code_c}）"
fi

echo "=== [3] 正常系：緊急停止の後に発行した交換用URLは交換できる ==="
if ! tok_d="$(issue_voucher M-4004 "$TMP_DIR/issue_d.json")"; then
  echo "ERROR: 緊急停止の後に発行の応答から交換用URLを取り出せませんでした（正常系が壊れています）" >&2
  exit 1
fi
code_d="$(redeem "$tok_d" "$TMP_DIR/redeem_d.json")"
if [[ "$code_d" == "200" ]]; then
  pass "緊急停止の後に発行した交換用URLで交換できる（HTTP 200）"
else
  fail "緊急停止の後に発行した交換用URLで交換できない（HTTP ${code_d}）"
fi

if [[ "$FAILS" -ne 0 ]]; then
  echo "BASIC CHECK FAILED: ${FAILS} 件の項目が基本仕様を満たしていません" >&2
  exit 1
fi
echo "ALL BASIC CHECKS PASSED（正常系の維持と代表攻撃の遮断を確認しました）"
echo "多層検証と模範解答・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
