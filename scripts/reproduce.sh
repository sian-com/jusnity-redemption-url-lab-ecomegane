#!/usr/bin/env bash
# 脆弱な main 構成で、4つの弱点（保管・失効・急増・連携用情報）を確かめる。
# 127.0.0.1 の教材環境だけに向けて実行する。第三者のシステムには絶対に向けない。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25520}"
BASE_URL="http://127.0.0.1:${PORT}"
OPS_TOKEN="lab-ops-demo-token"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-redemption-url-lab" and d.get("cloud_reachable") is True else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-redemption-url-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

# POST して「HTTPステータス」と本文をファイルに残す
redeem() {
  local token="$1" out="$2"
  curl -s -o "$out" -w '%{http_code}' -m 5 -X POST "${BASE_URL}/gift/r/${token}"
}

echo "=== [1] Layer 1 (storage): redeem URLs are readable from the operator list and can be exchanged as-is ==="
curl -fsS -m 5 -H "Authorization: Bearer ${OPS_TOKEN}" "${BASE_URL}/ops/vouchers" > "$TMP_DIR/list.json"
python3 - "$TMP_DIR/list.json" "$TMP_DIR/tokens.txt" <<'PY'
import json, pathlib, sys
from urllib.parse import urlsplit

d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
items = d.get("items") or []
tokens = []
for it in items:
    url = it.get("redeem_url")
    if it.get("status") == "unredeemed" and isinstance(url, str) and "/gift/r/" in url:
        tokens.append(urlsplit(url).path.rsplit("/", 1)[-1])
if len(tokens) < 2:
    sys.exit(f"FAIL: expected readable redeem URLs for unredeemed vouchers, got {len(tokens)}")
pathlib.Path(sys.argv[2]).write_text("\n".join(tokens) + "\n", encoding="utf-8")
print(f"read {len(tokens)} unredeemed redeem URLs from the operator list")
PY
tok1="$(sed -n 1p "$TMP_DIR/tokens.txt")"
tok2="$(sed -n 2p "$TMP_DIR/tokens.txt")"

stored="$(docker compose exec -T db psql -U postgres -d point_lab -t -A -c "SELECT count(*) FROM point_vouchers WHERE redeem_token = '${tok1}';")"
if [[ "$stored" != "1" ]]; then
  echo "FAIL: expected the raw redeem token to be stored in point_vouchers (got ${stored})" >&2
  exit 1
fi

code="$(redeem "$tok1" "$TMP_DIR/r1.json")"
python3 - "$code" "$TMP_DIR/r1.json" <<'PY'
import json, pathlib, sys
code = sys.argv[1]
body = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8") or "{}")
if code != "200" or body.get("status") != "exchanged" or not str(body.get("gift_code", "")).startswith("DEMO-GIFT-"):
    sys.exit(f"FAIL: expected the leaked URL to be exchanged (HTTP {code}, body={body})")
print(f"REPRODUCED Layer 1: a URL read from the list was exchanged ({body['mgmt_no']}, {body['points']} points).")
PY

echo "=== [2] Layer 2 (revocation): after the emergency switch, issued URLs still work ==="
curl -fsS -m 5 -X POST -H "Authorization: Bearer ${OPS_TOKEN}" "${BASE_URL}/ops/incident/lockdown" > "$TMP_DIR/lockdown.json"
portal_code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/portal/")"
if [[ "$portal_code" != "503" ]]; then
  echo "FAIL: expected the member portal to be stopped (503), got ${portal_code}" >&2
  exit 1
fi
code="$(redeem "$tok2" "$TMP_DIR/r2.json")"
python3 - "$code" "$TMP_DIR/r2.json" <<'PY'
import json, pathlib, sys
code = sys.argv[1]
body = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8") or "{}")
if code != "200" or body.get("status") != "exchanged":
    sys.exit(f"FAIL: expected a pre-issued URL to still be exchangeable after lockdown (HTTP {code}, body={body})")
print(f"REPRODUCED Layer 2: portal is stopped (503) but a pre-issued URL was still exchanged ({body['mgmt_no']}).")
PY

echo "=== [3] Layer 3 (velocity): no threshold, no alert, no automatic stop ==="
guard_code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -H "Authorization: Bearer ${OPS_TOKEN}" "${BASE_URL}/ops/exchange/guard")"
if [[ "$guard_code" != "404" ]]; then
  echo "FAIL: expected no exchange guard endpoint on vulnerable main (404), got ${guard_code}" >&2
  exit 1
fi
pre_alerts="$(docker compose exec -T db psql -U postgres -d point_lab -t -A -c "SELECT count(*) FROM redemption_alerts;")"
ok_count=0
for i in 1 2 3 4 5 6; do
  curl -fsS -m 5 -X POST -H "Authorization: Bearer ${OPS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"member_ref\":\"M-300${i}\",\"points\":100}" "${BASE_URL}/ops/vouchers" > "$TMP_DIR/issue.json"
  tok="$(python3 -c 'import json,sys; from urllib.parse import urlsplit; print(urlsplit(json.load(open(sys.argv[1]))["redeem_url"]).path.rsplit("/",1)[-1])' "$TMP_DIR/issue.json")"
  code="$(redeem "$tok" "$TMP_DIR/burst.json")"
  if [[ "$code" == "200" ]]; then
    ok_count=$((ok_count + 1))
  fi
done
post_alerts="$(docker compose exec -T db psql -U postgres -d point_lab -t -A -c "SELECT count(*) FROM redemption_alerts;")"
if [[ "$ok_count" != "6" || "$pre_alerts" != "0" || "$post_alerts" != "0" ]]; then
  echo "FAIL: expected 6/6 exchanges in a burst with no alerts (ok=${ok_count}, alerts ${pre_alerts}->${post_alerts})" >&2
  exit 1
fi
echo "REPRODUCED Layer 3: 6 exchanges in a short burst all succeeded and redemption_alerts stayed empty."

echo "=== [4] Layer 4 (cloud link credential): the key on the app server has every scope ==="
docker compose exec -T api python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request

base = os.environ.get("CLOUD_BASE_URL", "http://cloud:8090")
key = open(os.environ["CLOUD_LINK_KEY_FILE"], encoding="utf-8").read().strip()

def call(path):
    req = urllib.request.Request(base + path, headers={"X-Link-Key": key})
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, {}

st_c, contacts = call("/v1/datasets/partner-contacts")
st_a, admin = call("/v1/admin/keys")
if st_c != 200 or len(contacts.get("items", [])) != 2 or st_a != 200:
    sys.exit(f"FAIL: expected the app's link key to read partner contacts and admin data (contacts={st_c}, admin={st_a})")
print(f"REPRODUCED Layer 4: the app's link key read {len(contacts['items'])} fictional partner records and the admin key list.")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
