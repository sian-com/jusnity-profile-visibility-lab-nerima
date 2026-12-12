"""教材用の架空の講座チャット（プロフィール画面と参加者一覧だけの最小構成）。

実在する製品・サービスの仕様を写したものではありません。データはすべて架空です。
"""
import hashlib
import html
import json
import logging
import os
from datetime import date, datetime
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-cohort-chat-lab"
VARIANT = "hardened-solution"

PROFILE_FIELDS = ("display_name", "course", "email", "phone", "address", "staff_note")
VISIBILITY_VALUES = ("participants", "admin_only")
# 修正（役割権限層）：「管理者だけ」の項目を見られるのは admin の役割だけ（講師は含めない）
ADMIN_ONLY_VIEWER_ROLES = ("admin",)
# 修正（設定層）：設定が無い項目は既定で「管理者だけ」として扱う（既定で拒否）
DEFAULT_VISIBILITY = "admin_only"

logger = logging.getLogger("lab_chat")
app = FastAPI(title="Lab Cohort Chat Demo", docs_url=None, redoc_url=None, openapi_url=None)


@app.exception_handler(psycopg.Error)
async def handle_db_error(_request: Request, exc: psycopg.Error):
    logger.error("database error sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
    return JSONResponse(status_code=500, content={"detail": "internal_server_error"})


@app.middleware("http")
async def no_store(request: Request, call_next):
    response = await call_next(request)
    response.headers["Cache-Control"] = "no-store"
    return response


def json_default(obj):
    if isinstance(obj, (date, datetime)):
        return obj.isoformat()
    raise TypeError(f"not serializable: {type(obj)}")


def safe_html_json(data) -> str:
    return (
        json.dumps(data, ensure_ascii=False, default=json_default)
        .replace("<", "\\u003c")
        .replace(">", "\\u003e")
        .replace("&", "\\u0026")
    )


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def authenticate(conn, authorization: Optional[str]) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization.removeprefix("Bearer ").strip()
    if not token or len(token) > 128:
        raise HTTPException(status_code=401, detail="authentication_required")
    digest = hashlib.sha256(token.encode("utf-8")).hexdigest()
    row = conn.execute(
        "SELECT member_id, role, in_chat, display_name FROM lab_members WHERE token_sha256 = %s",
        (digest,),
    ).fetchone()
    if row is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    return row


def require_chat_member(viewer: dict) -> None:
    if not viewer["in_chat"]:
        raise HTTPException(status_code=403, detail="forbidden")


def require_admin(viewer: dict) -> None:
    if viewer["role"] != "admin":
        raise HTTPException(status_code=403, detail="forbidden")


def load_settings(conn) -> dict:
    rows = conn.execute("SELECT field_key, visibility FROM lab_profile_field_settings").fetchall()
    return {r["field_key"]: r["visibility"] for r in rows}


def effective_visibility(settings: dict, field: str) -> str:
    # 修正（設定層）：設定の行が無い項目（や知らない値）は「管理者だけ」として扱う（既定で拒否）
    visibility = settings.get(field)
    return visibility if visibility in VISIBILITY_VALUES else DEFAULT_VISIBILITY


def can_see(viewer: dict, target: dict, visibility: str) -> bool:
    if viewer["member_id"] == target["member_id"]:
        return True
    if visibility == "participants":
        return True
    # participants 以外（admin_only）は admin の役割だけ
    return viewer["role"] in ADMIN_ONLY_VIEWER_ROLES


def project_profile(viewer: dict, target: dict, settings: dict) -> dict:
    out = {"member_id": target["member_id"], "role": target["role"]}
    for field in PROFILE_FIELDS:
        if can_see(viewer, target, effective_visibility(settings, field)):
            out[field] = target[field]
    return out


def learner_view_fields(settings: dict) -> list[str]:
    viewer = {"member_id": "__preview_viewer__", "role": "learner"}
    target = {"member_id": "__preview_target__", "role": "learner"}
    return [f for f in PROFILE_FIELDS if can_see(viewer, target, effective_visibility(settings, f))]


MEMBER_COLUMNS = "member_id, role, display_name, course, email, phone, address, staff_note"


@app.get("/ready")
def ready():
    with get_conn() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_members").fetchone()["n"]
    return {"service": SERVICE_ID, "variant": VARIANT, "members_seeded": n}


@app.get("/api/me")
def me(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
    return {"member_id": viewer["member_id"], "role": viewer["role"], "display_name": viewer["display_name"]}


@app.get("/api/profiles/{member_id}")
def get_profile(member_id: str, authorization: Optional[str] = Header(default=None)):
    """プロフィール画面が使う API。項目ごとの表示範囲の設定に従って返す。"""
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_chat_member(viewer)
        target = conn.execute(
            f"SELECT {MEMBER_COLUMNS} FROM lab_members WHERE member_id = %s AND in_chat",
            (member_id,),
        ).fetchone()
        if target is None:
            raise HTTPException(status_code=404, detail="not_found")
        settings = load_settings(conn)
    return {"profile": project_profile(viewer, target, settings)}


def member_list_for(conn, viewer: dict) -> list[dict]:
    # 修正（応答データ層）：一覧にもプロフィール画面と同じ表示範囲の判定をサーバー側でかける
    rows = conn.execute(
        f"SELECT {MEMBER_COLUMNS} FROM lab_members WHERE in_chat ORDER BY member_id"
    ).fetchall()
    settings = load_settings(conn)
    return [project_profile(viewer, r, settings) for r in rows]


@app.get("/api/cohort/members")
def list_members(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_chat_member(viewer)
        items = member_list_for(conn, viewer)
    return {"count": len(items), "items": items}


@app.get("/chat", response_class=HTMLResponse)
def chat_page(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_chat_member(viewer)
        items = member_list_for(conn, viewer)
    names = "".join(f"<li>{html.escape(r.get('display_name', ''))}</li>" for r in items)
    data = safe_html_json({"items": items})
    body = (
        "<!doctype html><html lang=\"ja\"><head><meta charset=\"utf-8\"><title>講座チャット（教材）</title></head>"
        f"<body><h1>講座チャット（教材）</h1><ul id=\"members\">{names}</ul>"
        f"<script id=\"member-data\" type=\"application/json\">{data}</script></body></html>"
    )
    return HTMLResponse(body)


class StaffNoteIn(BaseModel):
    staff_note: str


@app.put("/api/admin/members/{member_id}/staff-note")
def put_staff_note(member_id: str, body: StaffNoteIn, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        cur = conn.execute(
            "UPDATE lab_members SET staff_note = %s WHERE member_id = %s AND in_chat",
            (body.staff_note[:500], member_id),
        )
        if cur.rowcount != 1:
            raise HTTPException(status_code=404, detail="not_found")
        conn.commit()
    return {"member_id": member_id, "updated": True}


@app.get("/api/admin/visibility")
def get_visibility(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        rows = conn.execute(
            "SELECT field_key, visibility, updated_by, updated_at FROM lab_profile_field_settings ORDER BY field_key"
        ).fetchall()
    return {"items": [{**r, "updated_at": r["updated_at"].isoformat()} for r in rows]}


class VisibilityIn(BaseModel):
    visibility: str


@app.put("/api/admin/visibility/{field_key}")
def put_visibility(field_key: str, body: VisibilityIn, authorization: Optional[str] = Header(default=None)):
    if body.visibility not in VISIBILITY_VALUES:
        raise HTTPException(status_code=422, detail="invalid_visibility")
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        cur = conn.execute(
            "UPDATE lab_profile_field_settings SET visibility = %s, updated_by = %s, updated_at = clock_timestamp() "
            "WHERE field_key = %s",
            (body.visibility, viewer["member_id"], field_key),
        )
        if cur.rowcount != 1:
            raise HTTPException(status_code=404, detail="not_found")
        conn.commit()
    return {"field_key": field_key, "visibility": body.visibility, "updated_by": viewer["member_id"]}


@app.get("/api/admin/visibility/preview")
def preview_visibility(authorization: Optional[str] = Header(default=None)):
    """受講者の役割で、他の参加者のプロフィールにどの項目が見えるか（確認用）。"""
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        settings = load_settings(conn)
    return {"as_role": "learner", "visible_fields_of_others": learner_view_fields(settings)}


class ReviewIn(BaseModel):
    # 修正（運用層）：確認したことは本文で明示させる（省略すると 422。既定値で確認済みにしない）
    confirmed: bool
    note: str = ""


def pending_changes(conn) -> list[dict]:
    """最後の確認記録より後に変わった表示設定を返す。

    判定の前に表示設定の表へ SHARE ロックをかけ、呼び出し元のトランザクションが終わるまで持ち続ける。
    SHARE は UPDATE・INSERT・DELETE（ROW EXCLUSIVE）とぶつかるので、
    - 実行中の設定変更があれば、それが確定するまで待ってから判定する（判定は確定した変更を必ず見る）。
    - 判定のあと、確認の記録や招待の書き込みが確定するまで、新しい設定変更は始まらない。
    このため「判定 → 別の取引で設定変更が確定 → 招待を書き込む」の入れ違いは起きず、
    設定変更の updated_at（clock_timestamp()）と確認の reviewed_at の前後も、確定した順と一致する。
    未確認の行が0件のときもロックはかかる（行ロックの FOR SHARE では0件のとき何も守れない）。
    """
    conn.execute("LOCK TABLE lab_profile_field_settings IN SHARE MODE")
    return conn.execute(
        "SELECT field_key, updated_by, updated_at FROM lab_profile_field_settings "
        "WHERE updated_at > COALESCE((SELECT max(reviewed_at) FROM lab_visibility_reviews), '-infinity'::timestamptz) "
        "ORDER BY field_key"
    ).fetchall()


@app.post("/api/admin/visibility/reviews", status_code=201)
def post_review(body: ReviewIn, authorization: Optional[str] = Header(default=None)):
    """修正（運用層）：設定を変えた本人以外の管理者が、受講者の役割での見え方を確かめて記録する。"""
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        if body.confirmed is not True:
            raise HTTPException(status_code=422, detail="review_not_confirmed")
        pending = pending_changes(conn)
        if any(r["updated_by"] == viewer["member_id"] for r in pending):
            raise HTTPException(status_code=403, detail="self_review_not_allowed")
        settings = load_settings(conn)
        fields = learner_view_fields(settings)
        row = conn.execute(
            "INSERT INTO lab_visibility_reviews (reviewer_id, learner_view_fields, note) VALUES (%s, %s, %s) "
            "RETURNING review_id",
            (viewer["member_id"], ",".join(fields), body.note[:200]),
        ).fetchone()
        conn.commit()
    return {"review_id": row["review_id"], "reviewer_id": viewer["member_id"], "learner_view_fields": fields}


@app.get("/api/admin/invites")
def list_invites(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        n = conn.execute("SELECT count(*) AS n FROM lab_invites").fetchone()["n"]
    return {"count": n}


@app.post("/api/admin/invites/send")
def send_invites(authorization: Optional[str] = Header(default=None)):
    """チャットへの招待を受講者と講師に送る（教材では送信記録を残すだけ）。"""
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        # 修正（運用層）：未確認の設定変更があるあいだは、誰が送る場合でも招待を送らない
        # （pending_changes のロックは commit まで続き、送信の途中で設定が変わることはない）
        if pending_changes(conn):
            raise HTTPException(status_code=409, detail="visibility_review_required")
        targets = conn.execute(
            "SELECT member_id FROM lab_members WHERE in_chat AND role IN ('learner', 'instructor') ORDER BY member_id"
        ).fetchall()
        for t in targets:
            conn.execute(
                "INSERT INTO lab_invites (member_id, sent_by) VALUES (%s, %s)",
                (t["member_id"], viewer["member_id"]),
            )
        conn.commit()
    return {"sent": len(targets)}


class ReportIn(BaseModel):
    category: str
    message: str


@app.post("/api/reports", status_code=201)
def post_report(body: ReportIn, authorization: Optional[str] = Header(default=None)):
    """受講者からの連絡を運営側の窓口で受け付ける。"""
    if body.category not in ("privacy", "general"):
        raise HTTPException(status_code=422, detail="invalid_category")
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_chat_member(viewer)
        row = conn.execute(
            "INSERT INTO lab_support_reports (reporter_id, category, message) VALUES (%s, %s, %s) RETURNING report_id",
            (viewer["member_id"], body.category, body.message[:1000]),
        ).fetchone()
        # 修正（運用層）：個人情報に関する連絡は、受け付けと同じトランザクションで発注元への報告記録を作る（本文は渡さない）
        if body.category == "privacy":
            conn.execute(
                "INSERT INTO lab_owner_escalations (report_id, category) VALUES (%s, %s)",
                (row["report_id"], body.category),
            )
        conn.commit()
    return {"report_id": row["report_id"], "status": "received"}


@app.get("/api/admin/reports")
def list_reports(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        require_admin(viewer)
        rows = conn.execute(
            "SELECT report_id, reporter_id, category, message, received_at FROM lab_support_reports ORDER BY report_id"
        ).fetchall()
    return {"items": [{**r, "received_at": r["received_at"].isoformat()} for r in rows]}


@app.get("/api/owner/escalations")
def owner_escalations(authorization: Optional[str] = Header(default=None)):
    """発注元の担当が、運営側から報告を受けた連絡の一覧を見る。"""
    with get_conn() as conn:
        viewer = authenticate(conn, authorization)
        if viewer["role"] != "owner":
            raise HTTPException(status_code=403, detail="forbidden")
        rows = conn.execute(
            "SELECT escalation_id, report_id, category, status, escalated_at FROM lab_owner_escalations "
            "ORDER BY escalation_id"
        ).fetchall()
    return {"items": [{**r, "escalated_at": r["escalated_at"].isoformat()} for r in rows]}
