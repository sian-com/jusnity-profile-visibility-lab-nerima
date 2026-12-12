#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正を別々に確かめる。
# どれか1つの層の修正を戻すと落ちる。拒否だけでなく正常な閲覧・操作が壊れていないことも確かめる。
# 1件でも期待と違えば終了コード 1 で止まる（判定は if と sys.exit で行い、assert は使わない）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22160}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-cohort-chat-lab"

TMP_DIR="$(mktemp -d)"
# [1c] で email の設定行を一時的に消す。途中で止まっても、退避した行を元の値（更新者・更新時刻も同じ）で戻す
EMAIL_ROW_REMOVED=0
EMAIL_BACKUP_TABLE="vf_email_setting_backup"
restore_email_row() {
  if [[ "$EMAIL_ROW_REMOVED" -eq 1 ]]; then
    # trap の中や if ! の条件の中では set -e が効かないため、失敗を明示して返す
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_cohort_chat -q -c \
      "BEGIN; INSERT INTO lab_profile_field_settings SELECT * FROM ${EMAIL_BACKUP_TABLE} ON CONFLICT (field_key) DO NOTHING; DROP TABLE ${EMAIL_BACKUP_TABLE}; COMMIT;" >/dev/null || return 1
    EMAIL_ROW_REMOVED=0
  fi
}
cleanup() {
  local rc=$?
  if ! restore_email_row; then
    echo "ERROR: could not restore the email visibility row (run: docker compose down -v)" >&2
    rc=1
  fi
  rm -rf "$TMP_DIR"
  exit "$rc"
}
trap cleanup EXIT
# 検査の目印は実行のたびに変える
MARK="vfmark$(date +%s)${RANDOM}"
MARK2="vfrep$(date +%s)${RANDOM}"
PROBE_FIELD="probe_field_${RANDOM}${RANDOM}"

get() { # get <token> <path> <outfile> -> HTTP status
  curl -sS -m 5 -D "$3.hdr" -o "$3" -w '%{http_code}' -H "Authorization: Bearer $1" "${BASE_URL}$2"
}
get_noauth() { # get_noauth <path> <outfile> -> HTTP status
  curl -sS -m 5 -o "$2" -w '%{http_code}' "${BASE_URL}$1"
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
expect_detail() { # expect_detail <label> <file> <detail>
  python3 - "$1" "$2" "$3" <<'PY'
import json, pathlib, sys
label, path, want = sys.argv[1:4]
try:
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
except Exception as e:
    sys.exit(f"FAIL: {label}: body is not JSON ({e})")
if d != {"detail": want}:
    sys.exit(f"FAIL: {label}: expected body {{'detail': {want!r}}}, got {d}")
PY
}
psql_q() { # psql_q <sql> -> value (exits on psql error)
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_cohort_chat -t -A -c "$1"
}

echo "=== [0] Waiting for ${SERVICE_ID} (hardened-solution) on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-cohort-chat-lab" and d.get("variant")=="hardened-solution" and d.get("members_seeded")==7 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

echo "=== [auth] Unauthenticated, invalid token and non-member access are rejected ==="
code="$(get_noauth /api/profiles/M-1002 "$TMP_DIR/a1.json")"
expect_code "no token -> profile" 401 "$code"
expect_detail "no token -> profile" "$TMP_DIR/a1.json" authentication_required
code="$(get invalid_token_xyz /api/cohort/members "$TMP_DIR/a2.json")"
expect_code "invalid token -> member list" 401 "$code"
expect_detail "invalid token -> member list" "$TMP_DIR/a2.json" authentication_required
code="$(get tok_owner_office /api/profiles/M-1002 "$TMP_DIR/a3.json")"
expect_code "owner (not in chat) -> profile" 403 "$code"
code="$(get tok_learner_01 /api/profiles/M-7001 "$TMP_DIR/a4.json")"
expect_code "learner -> profile of a non-chat member" 404 "$code"
echo "PASS [auth]"

echo "=== [1] Config layer: email is admin_only; new fields default to admin_only ==="
for target in M-1002 M-1003 M-8001 M-9001; do
  code="$(get tok_learner_01 "/api/profiles/${target}" "$TMP_DIR/l1_${target}.json")"
  expect_code "learner_01 -> profile ${target}" 200 "$code"
done
code="$(get tok_learner_01 /api/profiles/M-1001 "$TMP_DIR/l1_self.json")"
expect_code "learner_01 -> own profile" 200 "$code"
code="$(get tok_admin_ops_a /api/profiles/M-1002 "$TMP_DIR/l1_admin.json")"
expect_code "admin -> profile M-1002" 200 "$code"
code="$(get tok_admin_ops_a /api/admin/visibility/preview "$TMP_DIR/l1_preview.json")"
expect_code "admin -> learner preview" 200 "$code"
python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
load = lambda n: json.loads((d / n).read_text(encoding="utf-8"))
names = {"M-1002": "佐藤 美咲", "M-1003": "鈴木 由美", "M-8001": "田中 一郎", "M-9001": "高橋 次郎"}
for target, name in names.items():
    raw = (d / f"l1_{target}.json").read_text(encoding="utf-8")
    p = load(f"l1_{target}.json").get("profile") or {}
    if "email" in p or "@example.invalid" in raw:
        sys.exit(f"FAIL: learner_01 still sees an email on profile {target}")
    if p.get("display_name") != name or not p.get("course"):
        sys.exit(f"FAIL: learner_01 lost display_name/course on profile {target}: {p}")
me = load("l1_self.json").get("profile") or {}
if me.get("email") != "hanako.yamada@example.invalid" or me.get("phone") != "090-0000-0011":
    sys.exit(f"FAIL: learner_01 cannot see own email/phone: {me}")
adm = load("l1_admin.json").get("profile") or {}
if adm.get("email") != "misaki.sato@example.invalid":
    sys.exit(f"FAIL: admin cannot see the learner's email: {adm}")
pv = load("l1_preview.json")
if pv.get("visible_fields_of_others") != ["display_name", "course"]:
    sys.exit(f"FAIL: learner preview should be ['display_name', 'course'], got {pv}")
print("PASS [1a]: learners see only display_name/course of others; self and admin still see email; preview = display_name, course.")
PY
email_vis="$(psql_q "SELECT visibility FROM lab_profile_field_settings WHERE field_key = 'email';")"
if [[ "$email_vis" != "admin_only" ]]; then
  echo "FAIL: email visibility should be admin_only, got '${email_vis}'" >&2
  exit 1
fi
probe_vis="$(psql_q "BEGIN; INSERT INTO lab_profile_field_settings (field_key, updated_by) VALUES ('${PROBE_FIELD}', 'M-9001') RETURNING visibility; ROLLBACK;" | { grep -x -e admin_only -e participants || true; } | head -n 1)"
if [[ "$probe_vis" != "admin_only" ]]; then
  echo "FAIL: a newly added field should default to admin_only, got '${probe_vis}'" >&2
  exit 1
fi
echo "PASS [1b]: email setting = admin_only, and a new field row defaults to admin_only (rolled back)."

echo "=== [1c] Config layer: a field with no setting row is treated as admin_only by the app ==="
email_row_before="$(psql_q "SELECT field_key || '|' || visibility || '|' || updated_by || '|' || updated_at FROM lab_profile_field_settings WHERE field_key = 'email';")"
EMAIL_ROW_REMOVED=1
if ! psql_q "BEGIN; CREATE TABLE ${EMAIL_BACKUP_TABLE} AS SELECT * FROM lab_profile_field_settings WHERE field_key = 'email'; DELETE FROM lab_profile_field_settings WHERE field_key = 'email'; COMMIT;" >/dev/null; then
  EMAIL_ROW_REMOVED=0
  echo "FAIL: could not remove the email setting row temporarily" >&2
  exit 1
fi
left="$(psql_q "SELECT count(*) FROM lab_profile_field_settings WHERE field_key = 'email';")"
if [[ "$left" != "0" ]]; then
  echo "FAIL: email setting row still exists (count=${left})" >&2
  exit 1
fi
code="$(get tok_learner_01 /api/profiles/M-1002 "$TMP_DIR/l1c_p.json")"
expect_code "learner_01 -> profile M-1002 (no email row)" 200 "$code"
code="$(get tok_learner_01 /api/profiles/M-1003 "$TMP_DIR/l1c_p3.json")"
expect_code "learner_01 -> profile M-1003 (no email row)" 200 "$code"
code="$(get tok_learner_01 /api/profiles/M-1001 "$TMP_DIR/l1c_self.json")"
expect_code "learner_01 -> own profile (no email row)" 200 "$code"
code="$(get tok_admin_ops_a /api/profiles/M-1002 "$TMP_DIR/l1c_admin.json")"
expect_code "admin -> profile M-1002 (no email row)" 200 "$code"
code="$(get tok_admin_ops_a /api/admin/visibility/preview "$TMP_DIR/l1c_preview.json")"
expect_code "admin -> learner preview (no email row)" 200 "$code"
python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
load = lambda n: json.loads((d / n).read_text(encoding="utf-8"))
others = ("misaki.sato@", "yumi.suzuki@", "ichiro.tanaka@", "jiro.takahashi@", "keiko.nakamura@")
# Only the learner's profile view is checked here, so that reverting the response or role layer is reported
# by [2] or [3] instead of this config-layer step.
for n in ("l1c_p.json", "l1c_p3.json"):
    raw = (d / n).read_text(encoding="utf-8")
    hit = [e for e in others if e in raw]
    if hit:
        sys.exit(f"FAIL: with no email setting row, {n} still carries other members' email {hit} (default must be admin_only)")
p = load("l1c_p.json").get("profile") or {}
if "email" in p or p.get("display_name") != "佐藤 美咲":
    sys.exit(f"FAIL: learner view of M-1002 without the email row is wrong: keys={sorted(p)}")
me = load("l1c_self.json").get("profile") or {}
if me.get("email") != "hanako.yamada@example.invalid":
    sys.exit(f"FAIL: learner_01 lost own email when the email row is missing: {me}")
adm = load("l1c_admin.json").get("profile") or {}
if adm.get("email") != "misaki.sato@example.invalid":
    sys.exit(f"FAIL: admin lost the learner's email when the email row is missing: {adm}")
pv = load("l1c_preview.json")
if pv.get("visible_fields_of_others") != ["display_name", "course"]:
    sys.exit(f"FAIL: learner preview without the email row should be ['display_name', 'course'], got {pv}")
print("PASS [1c]: with the email setting row removed, a learner's profile view still gets no email of others; self and admin keep it.")
PY
restore_email_row
email_row_after="$(psql_q "SELECT field_key || '|' || visibility || '|' || updated_by || '|' || updated_at FROM lab_profile_field_settings WHERE field_key = 'email';")"
if [[ -z "$email_row_before" || "$email_row_after" != "$email_row_before" ]]; then
  echo "FAIL: email setting row was not restored as before (before='${email_row_before}', after='${email_row_after}')" >&2
  exit 1
fi
echo "PASS [1c-restore]: email setting row restored with the same visibility, updated_by and updated_at."

echo "=== [2] Response layer: member list and #member-data apply the same visibility rules ==="
note_body="{\"staff_note\": \"${MARK}\"}"
code="$(send PUT tok_admin_ops_a /api/admin/members/M-1002/staff-note "$note_body" "$TMP_DIR/note.json")"
expect_code "admin sets staff note of M-1002" 200 "$code"
xss_body='{"staff_note": "</script><b id=\"vf-break\">x</b>&"}'
code="$(send PUT tok_admin_ops_a /api/admin/members/M-1003/staff-note "$xss_body" "$TMP_DIR/note2.json")"
expect_code "admin sets staff note of M-1003" 200 "$code"
code="$(get tok_learner_01 /api/cohort/members "$TMP_DIR/l2_members.json")"
expect_code "learner_01 -> member list" 200 "$code"
code="$(get tok_learner_01 /chat "$TMP_DIR/l2_chat.html")"
expect_code "learner_01 -> chat page" 200 "$code"
code="$(get tok_admin_ops_a /api/cohort/members "$TMP_DIR/l2_admin_members.json")"
expect_code "admin -> member list" 200 "$code"
code="$(get tok_admin_ops_a /chat "$TMP_DIR/l2_admin_chat.html")"
expect_code "admin -> chat page" 200 "$code"
python3 - "$TMP_DIR" "$MARK" <<'PY'
import json, pathlib, re, sys
d = pathlib.Path(sys.argv[1]); mark = sys.argv[2]
for hp in ("l2_members.json.hdr", "l2_chat.html.hdr"):
    if "cache-control: no-store" not in (d / hp).read_text(encoding="utf-8").lower():
        sys.exit(f"FAIL: missing Cache-Control: no-store on {hp}")
raw = (d / "l2_members.json").read_text(encoding="utf-8")
html = (d / "l2_chat.html").read_text(encoding="utf-8")
secrets = [mark, "vf-break", "090-0000-0012", "090-0000-0013", "090-0000-0081", "090-0000-0091", "090-0000-0092",
           "東京都サンプル区2", "東京都サンプル区3", "東京都サンプル区8", "東京都サンプル区9", "在宅で受講", "平日夜に受講",
           "misaki.sato@", "yumi.suzuki@", "ichiro.tanaka@", "jiro.takahashi@", "keiko.nakamura@"]
for s in secrets:
    if s in raw or s in html:
        sys.exit(f"FAIL: learner-facing member list or chat page still carries '{s}'")
m = re.search(r'<script id="member-data" type="application/json">(.*?)</script>', html, re.S)
if not m:
    sys.exit("FAIL: script#member-data missing")
for label, items in (("api", json.loads(raw).get("items", [])), ("member-data", json.loads(m.group(1)).get("items", []))):
    if [x.get("member_id") for x in items] != ["M-1001", "M-1002", "M-1003", "M-8001", "M-9001", "M-9002"]:
        sys.exit(f"FAIL: {label} member ids mismatch")
    for x in items:
        if x["member_id"] == "M-1001":
            if x.get("email") != "hanako.yamada@example.invalid":
                sys.exit(f"FAIL: {label} lost the viewer's own email")
            continue
        if set(x) != {"member_id", "role", "display_name", "course"}:
            sys.exit(f"FAIL: {label} item {x['member_id']} keys={sorted(x)}")
ul = re.search(r'<ul id="members">(.*?)</ul>', html, re.S)
if not ul or "佐藤 美咲" not in ul.group(1) or "田中 一郎" not in ul.group(1):
    sys.exit("FAIL: visible member names missing from the chat page")
# The admin member list only has to keep working (all members and names). Whether it also carries
# admin-only fields is not a requirement (README step 2); admin's full view is checked on the profile API in [3].
adm = {x["member_id"]: x for x in json.loads((d / "l2_admin_members.json").read_text(encoding="utf-8")).get("items", [])}
if sorted(adm) != ["M-1001", "M-1002", "M-1003", "M-8001", "M-9001", "M-9002"] or adm["M-1002"].get("display_name") != "佐藤 美咲":
    sys.exit("FAIL: admin member list lost members or display names")
ahtml = (d / "l2_admin_chat.html").read_text(encoding="utf-8")
if "</script><b" in ahtml or "<b id=" in ahtml:
    sys.exit("FAIL: #member-data is not escaped for HTML")
am = re.search(r'<script id="member-data" type="application/json">(.*?)</script>', ahtml, re.S)
if not am:
    sys.exit("FAIL: admin script#member-data missing")
anote = {x["member_id"]: x for x in json.loads(am.group(1)).get("items", [])}.get("M-1003", {}).get("staff_note")
if anote != '</script><b id="vf-break">x</b>&':
    sys.exit(f"FAIL: admin #member-data should round-trip the escaped note, got {anote!r}")
print("PASS [2]: learner member list/#member-data carry only member_id, role, display_name, course of others; admin member list still lists everyone; embedded JSON is HTML-escaped.")
PY

echo "=== [3] Role layer: instructors do not see admin-only fields of learners ==="
code="$(get tok_instructor_c /api/profiles/M-1002 "$TMP_DIR/l3_p.json")"
expect_code "instructor -> profile M-1002" 200 "$code"
code="$(get tok_instructor_c /api/cohort/members "$TMP_DIR/l3_m.json")"
expect_code "instructor -> member list" 200 "$code"
code="$(get tok_instructor_c /chat "$TMP_DIR/l3_chat.html")"
expect_code "instructor -> chat page" 200 "$code"
code="$(get tok_instructor_c /api/profiles/M-8001 "$TMP_DIR/l3_self.json")"
expect_code "instructor -> own profile" 200 "$code"
code="$(get tok_admin_center_b /api/profiles/M-1002 "$TMP_DIR/l3_admin.json")"
expect_code "admin B -> profile M-1002" 200 "$code"
code="$(get tok_instructor_c /api/admin/visibility "$TMP_DIR/l3_settings.json")"
expect_code "instructor -> visibility settings" 403 "$code"
code="$(send POST tok_instructor_c /api/admin/invites/send '{}' "$TMP_DIR/l3_send.json")"
expect_code "instructor -> send invites" 403 "$code"
code="$(send PUT tok_instructor_c /api/admin/members/M-1002/staff-note "$note_body" "$TMP_DIR/l3_note.json")"
expect_code "instructor -> staff note" 403 "$code"
python3 - "$TMP_DIR" "$MARK" <<'PY'
import json, pathlib, re, sys
d = pathlib.Path(sys.argv[1]); mark = sys.argv[2]
raw_p = (d / "l3_p.json").read_text(encoding="utf-8")
p = json.loads(raw_p).get("profile") or {}
if set(p) != {"member_id", "role", "display_name", "course"} or p.get("display_name") != "佐藤 美咲":
    sys.exit(f"FAIL: instructor profile view of M-1002 has keys {sorted(p)}")
raw_m = (d / "l3_m.json").read_text(encoding="utf-8")
html = (d / "l3_chat.html").read_text(encoding="utf-8")
cm = re.search(r'<script id="member-data" type="application/json">(.*?)</script>', html, re.S)
if not cm:
    sys.exit("FAIL: instructor script#member-data missing")
# Decode the embedded JSON as well, so values written as \uXXXX are also found.
raw_c = html + "\n" + json.dumps(json.loads(cm.group(1)), ensure_ascii=False)
ul = re.search(r'<ul id="members">(.*?)</ul>', html, re.S)
if not ul or "佐藤 美咲" not in ul.group(1) or "山田 花子" not in ul.group(1):
    sys.exit("FAIL: visible member names missing from the instructor chat page")
for s in (mark, "vf-break", "090-0000-0011", "090-0000-0012", "090-0000-0013", "東京都サンプル区1", "東京都サンプル区2",
          "東京都サンプル区3", "面談メモ", "hanako.yamada@", "misaki.sato@", "yumi.suzuki@"):
    for label, raw in (("profile", raw_p), ("member list", raw_m), ("chat page", raw_c)):
        if s in raw:
            sys.exit(f"FAIL: instructor still sees '{s}' in the {label}")
me = json.loads((d / "l3_self.json").read_text(encoding="utf-8")).get("profile") or {}
if me.get("phone") != "090-0000-0081":
    sys.exit("FAIL: instructor cannot see own phone")
adm = json.loads((d / "l3_admin.json").read_text(encoding="utf-8")).get("profile") or {}
if adm.get("phone") != "090-0000-0012" or adm.get("address") != "東京都サンプル区2-2-2" or adm.get("staff_note") != mark:
    sys.exit("FAIL: admin B lost admin-only fields of M-1002")
print("PASS [3]: instructor sees display_name/course of learners only (profile, member list and #member-data), keeps own fields, and cannot use admin APIs; admin B still sees all fields.")
PY

echo "=== [4] Operations layer: second-person review before invites, and immediate escalation of privacy reports ==="
inv_count() {
  local c
  c="$(get tok_admin_ops_a /api/admin/invites "$TMP_DIR/inv.json")"
  expect_code "invite count" 200 "$c"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); n=d.get("count"); sys.exit(0) if isinstance(n,int) else sys.exit("FAIL: bad invite count")' "$TMP_DIR/inv.json"
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["count"])' "$TMP_DIR/inv.json"
}
vis_body='{"visibility": "participants"}'
ok_review='{"confirmed": true, "note": "checked as learner"}'
c0="$(inv_count)"
code="$(send PUT tok_admin_ops_a /api/admin/visibility/course "$vis_body" "$TMP_DIR/l4_put1.json")"
expect_code "admin A changes course visibility" 200 "$code"
code="$(send POST tok_admin_ops_a /api/admin/invites/send '{}' "$TMP_DIR/l4_send1.json")"
expect_code "admin A sends invites right after own change" 409 "$code"
expect_detail "blocked invite" "$TMP_DIR/l4_send1.json" visibility_review_required
code="$(send POST tok_admin_ops_a /api/admin/visibility/reviews "$ok_review" "$TMP_DIR/l4_self.json")"
expect_code "admin A reviews own change" 403 "$code"
expect_detail "self review" "$TMP_DIR/l4_self.json" self_review_not_allowed
code="$(send POST tok_learner_01 /api/admin/visibility/reviews "$ok_review" "$TMP_DIR/l4_learner_rev.json")"
expect_code "learner posts a review" 403 "$code"
unconfirmed_review='{"confirmed": false}'
code="$(send POST tok_admin_center_b /api/admin/visibility/reviews "$unconfirmed_review" "$TMP_DIR/l4_unconf.json")"
expect_code "admin B posts an unconfirmed review" 422 "$code"
code="$(send POST tok_admin_center_b /api/admin/visibility/reviews '{}' "$TMP_DIR/l4_empty_rev.json")"
expect_code "admin B posts a review without confirmed" 422 "$code"
code="$(send POST tok_admin_ops_a /api/admin/invites/send '{}' "$TMP_DIR/l4_send2.json")"
expect_code "invites still blocked after rejected reviews" 409 "$code"
c1="$(inv_count)"
if [[ "$c1" != "$c0" ]]; then
  echo "FAIL: blocked invite attempts must not add invite rows (before=${c0}, after=${c1})" >&2
  exit 1
fi
code="$(send POST tok_admin_center_b /api/admin/visibility/reviews "$ok_review" "$TMP_DIR/l4_rev_b.json")"
expect_code "admin B reviews admin A's change" 201 "$code"
code="$(send POST tok_admin_ops_a /api/admin/invites/send '{}' "$TMP_DIR/l4_send3.json")"
expect_code "invites after second-person review" 200 "$code"
c2="$(inv_count)"
code="$(send PUT tok_admin_center_b /api/admin/visibility/course "$vis_body" "$TMP_DIR/l4_put2.json")"
expect_code "admin B changes course visibility again" 200 "$code"
code="$(send POST tok_admin_center_b /api/admin/invites/send '{}' "$TMP_DIR/l4_send4.json")"
expect_code "invites blocked again after a new change" 409 "$code"
expect_detail "blocked invite after admin B's change" "$TMP_DIR/l4_send4.json" visibility_review_required
# 変更していない管理者（A）が送っても止まること（「送る本人の変更だけを見る」誤った実装を落とす）
code="$(send POST tok_admin_ops_a /api/admin/invites/send '{}' "$TMP_DIR/l4_send4a.json")"
expect_code "admin A (not the changer) sends while admin B's change is unreviewed" 409 "$code"
expect_detail "blocked invite by a non-changer" "$TMP_DIR/l4_send4a.json" visibility_review_required
c3="$(inv_count)"
if [[ "$c3" != "$c2" ]]; then
  echo "FAIL: blocked invite attempts after admin B's change must not add invite rows (before=${c2}, after=${c3})" >&2
  exit 1
fi
code="$(send POST tok_admin_ops_a /api/admin/visibility/reviews "$ok_review" "$TMP_DIR/l4_rev_a.json")"
expect_code "admin A reviews admin B's change" 201 "$code"
code="$(send POST tok_admin_center_b /api/admin/invites/send '{}' "$TMP_DIR/l4_send5.json")"
expect_code "invites after admin A's review" 200 "$code"
python3 - "$TMP_DIR" "$c0" "$c2" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1]); c0 = int(sys.argv[2]); c2 = int(sys.argv[3])
rev = json.loads((d / "l4_rev_b.json").read_text(encoding="utf-8"))
if rev.get("reviewer_id") != "M-9002" or rev.get("learner_view_fields") != ["display_name", "course"]:
    sys.exit(f"FAIL: review record should keep reviewer and learner view, got {rev}")
s3 = json.loads((d / "l4_send3.json").read_text(encoding="utf-8"))
if s3.get("sent") != 4 or c2 != c0 + 4:
    sys.exit(f"FAIL: expected 4 invites after review (sent={s3}, before={c0}, after={c2})")
print("PASS [4a]: own change -> 409, self review -> 403, learner review -> 403, unconfirmed or omitted confirmed -> 422; another admin's review unlocks sending; a new change by admin B locks sending for admin B and admin A alike.")
PY
report_body="{\"category\": \"privacy\", \"message\": \"my email is visible to others ${MARK2}\"}"
code="$(send POST tok_learner_02 /api/reports "$report_body" "$TMP_DIR/l4_rep.json")"
expect_code "learner_02 privacy report" 201 "$code"
gen_body="{\"category\": \"general\", \"message\": \"schedule question ${MARK2}\"}"
code="$(send POST tok_learner_02 /api/reports "$gen_body" "$TMP_DIR/l4_gen.json")"
expect_code "learner_02 general report" 201 "$code"
code="$(get tok_owner_office /api/owner/escalations "$TMP_DIR/l4_esc.json")"
expect_code "owner -> escalations" 200 "$code"
code="$(get tok_learner_02 /api/owner/escalations "$TMP_DIR/l4_esc_l.json")"
expect_code "learner -> owner escalations" 403 "$code"
code="$(get tok_admin_ops_a /api/owner/escalations "$TMP_DIR/l4_esc_a.json")"
expect_code "admin -> owner escalations" 403 "$code"
code="$(get_noauth /api/owner/escalations "$TMP_DIR/l4_esc_n.json")"
expect_code "no token -> owner escalations" 401 "$code"
bad_body='{"category": "other", "message": "x"}'
code="$(send POST tok_learner_02 /api/reports "$bad_body" "$TMP_DIR/l4_bad.json")"
expect_code "invalid report category" 422 "$code"
python3 - "$TMP_DIR" "$MARK2" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1]); mark = sys.argv[2]
rid = json.loads((d / "l4_rep.json").read_text(encoding="utf-8")).get("report_id")
gid = json.loads((d / "l4_gen.json").read_text(encoding="utf-8")).get("report_id")
raw = (d / "l4_esc.json").read_text(encoding="utf-8")
items = json.loads(raw).get("items", [])
hit = [x for x in items if x.get("report_id") == rid]
if not isinstance(rid, int) or len(hit) != 1 or hit[0].get("category") != "privacy":
    sys.exit(f"FAIL: privacy report {rid} should appear once in the owner's list, got {hit}")
if any(x.get("report_id") == gid for x in items):
    sys.exit("FAIL: a general report should not be escalated as privacy")
if mark in raw or "my email" in raw:
    sys.exit("FAIL: the owner's list must not carry the report body")
print(f"PASS [4b]: privacy report {rid} reached the owner's list at once without its body; general report {gid} did not; only the owner can read the list.")
PY

echo "ALL HARDENING CHECKS PASSED"
