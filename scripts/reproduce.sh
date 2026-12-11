#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の問題が実際に起きることを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22160}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-cohort-chat-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
# 検査の目印は実行のたびに変える
MARK="rpmark$(date +%s)${RANDOM}"

get() { # get <token> <path> <outfile> -> HTTP status
  curl -sS -m 5 -o "$3" -w '%{http_code}' -H "Authorization: Bearer $1" "${BASE_URL}$2"
}
send() { # send <method> <token> <path> <json> <outfile> -> HTTP status
  curl -sS -m 5 -o "$5" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $2" \
    -H 'Content-Type: application/json' --data "$4" "${BASE_URL}$3"
}
expect_code() { # expect_code <label> <want> <got>
  if [[ "$#" -ne 3 ]]; then
    echo "FAIL: expect_code got $# arguments (split request?)" >&2
    exit 1
  fi
  if [[ "$3" != "$2" ]]; then
    echo "FAIL: ${1}: expected HTTP $2, got $3" >&2
    exit 1
  fi
}

echo "=== [0] Waiting for ${SERVICE_ID} on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-cohort-chat-lab" and d.get("members_seeded")==7 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

echo "=== [1] Config layer: a learner opens another learner's profile and sees the email ==="
code="$(get tok_learner_01 /api/profiles/M-1002 "$TMP_DIR/p1.json")"
expect_code "learner_01 -> profile M-1002" 200 "$code"
python3 - "$TMP_DIR/p1.json" <<'PY'
import json, pathlib, sys
p = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("profile") or {}
if p.get("display_name") != "佐藤 美咲":
    sys.exit(f"FAIL: unexpected profile {p}")
if p.get("email") != "misaki.sato@example.invalid":
    sys.exit("FAIL: expected the other learner's email to be visible on vulnerable main")
print("REPRODUCED [1]: learner M-1001 read the email of learner M-1002 from the profile API (email visibility = participants).")
PY

echo "=== [2] Response layer: the member list returns admin-only fields that the screen does not draw ==="
note_body="{\"staff_note\": \"${MARK}\"}"
code="$(send PUT tok_admin_ops_a /api/admin/members/M-1002/staff-note "$note_body" "$TMP_DIR/note.json")"
expect_code "admin sets staff note" 200 "$code"
code="$(get tok_learner_01 /api/cohort/members "$TMP_DIR/members.json")"
expect_code "learner_01 -> member list" 200 "$code"
code="$(get tok_learner_01 /chat "$TMP_DIR/chat.html")"
expect_code "learner_01 -> chat page" 200 "$code"
python3 - "$TMP_DIR/members.json" "$TMP_DIR/chat.html" "$MARK" <<'PY'
import json, pathlib, re, sys
members = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
html = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
mark = sys.argv[3]
other = {x.get("member_id"): x for x in members.get("items", [])}.get("M-1002") or {}
if other.get("phone") != "090-0000-0012" or other.get("address") != "東京都サンプル区2-2-2" or other.get("staff_note") != mark:
    sys.exit(f"FAIL: expected admin-only fields of M-1002 in the member list on vulnerable main, got keys {sorted(other)}")
m = re.search(r'<script id="member-data" type="application/json">(.*?)</script>', html, re.S)
if not m:
    sys.exit("FAIL: script#member-data not found")
embedded = {x.get("member_id"): x for x in json.loads(m.group(1)).get("items", [])}.get("M-1002") or {}
if embedded.get("staff_note") != mark or embedded.get("phone") != "090-0000-0012":
    sys.exit("FAIL: expected admin-only fields embedded in the chat page on vulnerable main")
visible = re.search(r'<ul id="members">(.*?)</ul>', html, re.S)
if not visible or mark in visible.group(1) or "090-0000-0012" in visible.group(1):
    sys.exit("FAIL: expected the visible list to show names only")
print("REPRODUCED [2]: the visible list shows names only, but /api/cohort/members and #member-data carry phone, address and staff_note of other members.")
PY

echo "=== [3] Role layer: an instructor sees admin-only fields of a learner ==="
code="$(get tok_instructor_c /api/profiles/M-1002 "$TMP_DIR/inst.json")"
expect_code "instructor -> profile M-1002" 200 "$code"
python3 - "$TMP_DIR/inst.json" "$MARK" <<'PY'
import json, pathlib, sys
p = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("profile") or {}
if p.get("phone") != "090-0000-0012" or p.get("address") != "東京都サンプル区2-2-2" or p.get("staff_note") != sys.argv[2]:
    sys.exit(f"FAIL: expected the instructor to see admin-only fields on vulnerable main, got keys {sorted(p)}")
print("REPRODUCED [3]: instructor M-8001 read phone, address and staff_note of learner M-1002 (admin_only is treated as staff-visible).")
PY

echo "=== [4] Operations layer: invites go out without a second-person review, and a privacy report never reaches the owner ==="
code="$(get tok_admin_ops_a /api/admin/invites "$TMP_DIR/inv0.json")"
expect_code "invite count (before)" 200 "$code"
vis_body='{"visibility": "participants"}'
code="$(send PUT tok_admin_ops_a /api/admin/visibility/course "$vis_body" "$TMP_DIR/vis.json")"
expect_code "admin A changes a visibility setting" 200 "$code"
code="$(send POST tok_admin_ops_a /api/admin/invites/send '{}' "$TMP_DIR/send.json")"
expect_code "admin A sends invites right after own change (no review)" 200 "$code"
code="$(get tok_admin_ops_a /api/admin/invites "$TMP_DIR/inv1.json")"
expect_code "invite count (after)" 200 "$code"
report_body="{\"category\": \"privacy\", \"message\": \"other learners can see my email ${MARK}\"}"
code="$(send POST tok_learner_01 /api/reports "$report_body" "$TMP_DIR/report.json")"
expect_code "learner_01 privacy report" 201 "$code"
code="$(get tok_owner_office /api/owner/escalations "$TMP_DIR/esc.json")"
expect_code "owner -> escalations" 200 "$code"
python3 - "$TMP_DIR/inv0.json" "$TMP_DIR/inv1.json" "$TMP_DIR/send.json" "$TMP_DIR/report.json" "$TMP_DIR/esc.json" <<'PY'
import json, pathlib, sys
inv0, inv1, sent, rep, esc = (json.loads(pathlib.Path(x).read_text(encoding="utf-8")) for x in sys.argv[1:6])
if sent.get("sent") != 4 or inv1.get("count") != inv0.get("count", -99) + 4:
    sys.exit(f"FAIL: expected 4 invites to be sent without review (sent={sent}, before={inv0}, after={inv1})")
rid = rep.get("report_id")
if not isinstance(rid, int):
    sys.exit(f"FAIL: unexpected report response {rep}")
if any(x.get("report_id") == rid for x in esc.get("items", [])):
    sys.exit("FAIL: expected the privacy report not to be escalated on vulnerable main")
print(f"REPRODUCED [4]: admin M-9001 changed a setting and sent 4 invites with no second-person review; privacy report {rid} is not in the owner's list.")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
