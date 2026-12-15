-- 教材用の架空データベース初期化スクリプト（実在の人物・企業・ギフト・認証情報は一切含まない）

CREATE ROLE point_app LOGIN PASSWORD 'point_app_demo_pass';

CREATE SEQUENCE voucher_no_seq START 101;

-- ポイント交換券（交換用URLを持つ者が換金できる）
CREATE TABLE point_vouchers (
    mgmt_no TEXT PRIMARY KEY,
    member_ref TEXT NOT NULL,
    points INTEGER NOT NULL CHECK (points > 0),
    -- 弱点1（保管）：交換用URLの秘密部分と、URLそのものを元に戻せる形のまま保管している
    redeem_token TEXT NOT NULL UNIQUE,
    redeem_url TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'unredeemed' CHECK (status IN ('unredeemed', 'redeemed', 'revoked')),
    issued_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    redeemed_at TIMESTAMPTZ,
    revoked_at TIMESTAMPTZ
);

INSERT INTO point_vouchers (mgmt_no, member_ref, points, redeem_token, redeem_url, status, issued_at, redeemed_at) VALUES
    ('PV-000001', 'M-1001', 500,  'rv_seed01_Lndy8uUaYMLOL1wkQ8qiJFV9', 'http://127.0.0.1:25520/gift/r/rv_seed01_Lndy8uUaYMLOL1wkQ8qiJFV9', 'unredeemed', '2026-09-01T10:00:00+09:00', NULL),
    ('PV-000002', 'M-1002', 300,  'rv_seed02_ZrKfk7ADDMY2rOq34nqWA_ok', 'http://127.0.0.1:25520/gift/r/rv_seed02_ZrKfk7ADDMY2rOq34nqWA_ok', 'unredeemed', '2026-09-03T10:00:00+09:00', NULL),
    ('PV-000003', 'M-1003', 1000, 'rv_seed03_JbUiFRfo0HeUnJo-pNytbF7Q', 'http://127.0.0.1:25520/gift/r/rv_seed03_JbUiFRfo0HeUnJo-pNytbF7Q', 'unredeemed', '2026-09-10T10:00:00+09:00', NULL),
    ('PV-000004', 'M-1004', 200,  'rv_seed04_jEUQobR-nHS6zvXfJ6FAjZwJ', 'http://127.0.0.1:25520/gift/r/rv_seed04_jEUQobR-nHS6zvXfJ6FAjZwJ', 'unredeemed', '2026-09-15T10:00:00+09:00', NULL),
    ('PV-000005', 'M-1005', 700,  'rv_seed05_QOCNzy67R23URdSJyxLw96pr', 'http://127.0.0.1:25520/gift/r/rv_seed05_QOCNzy67R23URdSJyxLw96pr', 'unredeemed', '2026-10-01T10:00:00+09:00', NULL),
    ('PV-000006', 'M-1006', 400,  'rv_seed06_cB5POiFmNd1OOAYMYAvZsI9Z', 'http://127.0.0.1:25520/gift/r/rv_seed06_cB5POiFmNd1OOAYMYAvZsI9Z', 'unredeemed', '2026-10-05T10:00:00+09:00', NULL),
    ('PV-000007', 'M-1001', 300,  'rv_seed07_jzqxIsUiHWEYOYmS0aWLvcZQ', 'http://127.0.0.1:25520/gift/r/rv_seed07_jzqxIsUiHWEYOYmS0aWLvcZQ', 'redeemed',   '2026-08-01T10:00:00+09:00', '2026-08-02T09:00:00+09:00'),
    ('PV-000008', 'M-1007', 600,  'rv_seed08_bfeT2c_oXtmvhkBZQeMP5Bdy', 'http://127.0.0.1:25520/gift/r/rv_seed08_bfeT2c_oXtmvhkBZQeMP5Bdy', 'redeemed',   '2026-08-05T10:00:00+09:00', '2026-08-06T09:00:00+09:00');

-- 交換の記録（ギフトコードそのものは保管しない）
CREATE TABLE redemptions (
    redemption_id SERIAL PRIMARY KEY,
    mgmt_no TEXT NOT NULL REFERENCES point_vouchers(mgmt_no),
    points INTEGER NOT NULL,
    redeemed_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 交換の急増を知らせる警報の表（弱点3：main では誰も書き込まない）
CREATE TABLE redemption_alerts (
    alert_id SERIAL PRIMARY KEY,
    raised_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    alert_kind TEXT NOT NULL,
    window_seconds INTEGER NOT NULL,
    redemption_count INTEGER NOT NULL,
    points_total INTEGER NOT NULL
);

CREATE TABLE system_flags (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    portal_stopped BOOLEAN NOT NULL DEFAULT FALSE
);
INSERT INTO system_flags (id, portal_stopped) VALUES (1, FALSE);

GRANT SELECT, INSERT, UPDATE ON point_vouchers, redemptions, redemption_alerts, system_flags TO point_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO point_app;
