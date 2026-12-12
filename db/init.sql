-- 教材用の架空データだけを入れる初期化スクリプト（実在の人物・団体・サービスとは無関係）

CREATE ROLE lab_chat_app LOGIN PASSWORD 'lab_chat_app_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE;

-- 講座チャットの参加者（管理者・講師・受講者）と、チャットに参加しない発注元の担当
CREATE TABLE lab_members (
    member_id    TEXT PRIMARY KEY,
    role         TEXT NOT NULL CHECK (role IN ('admin', 'instructor', 'learner', 'owner')),
    in_chat      BOOLEAN NOT NULL,
    display_name TEXT NOT NULL,
    course       TEXT NOT NULL,
    email        TEXT NOT NULL,
    phone        TEXT NOT NULL,
    address      TEXT NOT NULL,
    staff_note   TEXT NOT NULL DEFAULT '',
    token_sha256 TEXT NOT NULL UNIQUE
);

-- プロフィールの項目ごとの表示範囲（participants＝チャット参加者全員／admin_only＝管理者だけ）
-- 設定の誤り（教材）：新しい項目の既定値が「参加者全員」になっている
CREATE TABLE lab_profile_field_settings (
    field_key  TEXT PRIMARY KEY,
    visibility TEXT NOT NULL DEFAULT 'participants' CHECK (visibility IN ('participants', 'admin_only')),
    updated_by TEXT NOT NULL REFERENCES lab_members(member_id),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

-- 表示設定の確認記録（誰が・いつ・受講者の役割で何が見えたか）
CREATE TABLE lab_visibility_reviews (
    review_id           BIGSERIAL PRIMARY KEY,
    reviewer_id         TEXT NOT NULL REFERENCES lab_members(member_id),
    reviewed_at         TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    learner_view_fields TEXT NOT NULL,
    note                TEXT NOT NULL DEFAULT ''
);

-- 招待の送信記録
CREATE TABLE lab_invites (
    invite_id  BIGSERIAL PRIMARY KEY,
    member_id  TEXT NOT NULL REFERENCES lab_members(member_id),
    sent_by    TEXT NOT NULL REFERENCES lab_members(member_id),
    sent_at    TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

-- 受講者からの連絡（運営側の窓口が受け付ける）
CREATE TABLE lab_support_reports (
    report_id   BIGSERIAL PRIMARY KEY,
    reporter_id TEXT NOT NULL REFERENCES lab_members(member_id),
    category    TEXT NOT NULL CHECK (category IN ('privacy', 'general')),
    message     TEXT NOT NULL,
    received_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

-- 発注元への報告記録（本文は持たない）
CREATE TABLE lab_owner_escalations (
    escalation_id BIGSERIAL PRIMARY KEY,
    report_id     BIGINT NOT NULL UNIQUE REFERENCES lab_support_reports(report_id),
    category      TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'reported_to_owner',
    escalated_at  TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO lab_members (member_id, role, in_chat, display_name, course, email, phone, address, staff_note, token_sha256) VALUES
    ('M-9001', 'admin',      TRUE,  '高橋 次郎', '運営担当',           'jiro.takahashi@example.invalid', '090-0000-0091', '東京都サンプル区9-1-1', '',                       encode(sha256(convert_to('tok_admin_ops_a', 'UTF8')), 'hex')),
    ('M-9002', 'admin',      TRUE,  '中村 恵子', '運営事務局',         'keiko.nakamura@example.invalid', '090-0000-0092', '東京都サンプル区9-2-2', '',                       encode(sha256(convert_to('tok_admin_center_b', 'UTF8')), 'hex')),
    ('M-8001', 'instructor', TRUE,  '田中 一郎', '講師（表計算実務）', 'ichiro.tanaka@example.invalid',  '090-0000-0081', '東京都サンプル区8-1-1', '',                       encode(sha256(convert_to('tok_instructor_c', 'UTF8')), 'hex')),
    ('M-1001', 'learner',    TRUE,  '山田 花子', 'デザイン基礎コース', 'hanako.yamada@example.invalid',  '090-0000-0011', '東京都サンプル区1-1-1', '面談メモ：連絡は午前希望', encode(sha256(convert_to('tok_learner_01', 'UTF8')), 'hex')),
    ('M-1002', 'learner',    TRUE,  '佐藤 美咲', '表計算実務コース',   'misaki.sato@example.invalid',    '090-0000-0012', '東京都サンプル区2-2-2', '面談メモ：在宅で受講',     encode(sha256(convert_to('tok_learner_02', 'UTF8')), 'hex')),
    ('M-1003', 'learner',    TRUE,  '鈴木 由美', '文書作成コース',     'yumi.suzuki@example.invalid',    '090-0000-0013', '東京都サンプル区3-3-3', '面談メモ：平日夜に受講',   encode(sha256(convert_to('tok_learner_03', 'UTF8')), 'hex')),
    ('M-7001', 'owner',      FALSE, '伊藤 健',   '発注元担当',         'ken.ito@example.invalid',        '090-0000-0071', '東京都サンプル区7-1-1', '',                       encode(sha256(convert_to('tok_owner_office', 'UTF8')), 'hex'));

-- 設定の誤り（教材）：本来は管理者だけが見る email を「参加者全員」にしている
INSERT INTO lab_profile_field_settings (field_key, visibility, updated_by) VALUES
    ('display_name', 'participants', 'M-9001'),
    ('course',       'participants', 'M-9001'),
    ('email',        'participants', 'M-9001'),
    ('phone',        'admin_only',   'M-9001'),
    ('address',      'admin_only',   'M-9001'),
    ('staff_note',   'admin_only',   'M-9001');

-- アプリの接続ロールは一般ロール（この権限はどちらのブランチでも同じで、演習の層には含めない）
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_chat_app;
GRANT SELECT ON lab_members TO lab_chat_app;
GRANT UPDATE (staff_note) ON lab_members TO lab_chat_app;
GRANT SELECT, UPDATE ON lab_profile_field_settings TO lab_chat_app;
GRANT SELECT, INSERT ON lab_visibility_reviews, lab_invites, lab_support_reports, lab_owner_escalations TO lab_chat_app;
GRANT USAGE ON SEQUENCE lab_visibility_reviews_review_id_seq, lab_invites_invite_id_seq,
    lab_support_reports_report_id_seq, lab_owner_escalations_escalation_id_seq TO lab_chat_app;
