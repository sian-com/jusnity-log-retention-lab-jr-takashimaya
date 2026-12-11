-- 教材用の架空データ（実在の人物・組織とは関係ありません）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

CREATE TABLE lab_staff (
    staff_id          SERIAL PRIMARY KEY,
    registration_ref  TEXT NOT NULL UNIQUE,
    full_name         TEXT NOT NULL,
    phone             TEXT NOT NULL,
    email             TEXT NOT NULL,
    address           TEXT NOT NULL,
    bank_account      TEXT NOT NULL,
    emergency_contact TEXT,
    password_hash     TEXT NOT NULL,
    contract_start    DATE NOT NULL,
    last_worked_on    DATE NOT NULL,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 保存期間処理の実行記録（何件消したか）
CREATE TABLE lab_retention_runs (
    run_id       SERIAL PRIMARY KEY,
    run_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    db_deleted   INTEGER NOT NULL,
    logs_deleted INTEGER NOT NULL
);

-- データベースは「最後に就労した日から5年」を保存期間とする（教材の設定）。
-- LAB-0005・LAB-0006 は保存期間を過ぎた行で、保存期間処理で消える。
INSERT INTO lab_staff (registration_ref, full_name, phone, email, address, bank_account, emergency_contact, password_hash, contract_start, last_worked_on) VALUES
  ('LAB-0001', '山田 太郎', '090-0000-0011', 'taro.yamada@example.invalid',   '東京都サンプル区サンプル町1-1', 'サンプル銀行 普通 1000001', '山田 家族 090-0000-0031', 'pbkdf2_sha256$seed$not-a-real-hash', current_date - interval '3 years',  current_date - interval '30 days'),
  ('LAB-0002', '佐藤 花子', '090-0000-0012', 'hanako.sato@example.invalid',   '東京都サンプル区サンプル町2-1', 'サンプル銀行 普通 1000002', '佐藤 家族 090-0000-0032', 'pbkdf2_sha256$seed$not-a-real-hash', current_date - interval '2 years',  current_date - interval '200 days'),
  ('LAB-0003', '鈴木 一郎', '090-0000-0013', 'ichiro.suzuki@example.invalid', '東京都サンプル区サンプル町3-1', 'サンプル銀行 普通 1000003', NULL,                      'pbkdf2_sha256$seed$not-a-real-hash', current_date - interval '6 years',  current_date - interval '4 years'),
  ('LAB-0004', '高橋 次郎', '090-0000-0014', 'jiro.takahashi@example.invalid','東京都サンプル区サンプル町4-1', 'サンプル銀行 普通 1000004', '高橋 家族 090-0000-0034', 'pbkdf2_sha256$seed$not-a-real-hash', current_date - interval '1 year',   current_date - interval '10 days'),
  ('LAB-0005', '田中 美咲', '090-0000-0015', 'misaki.tanaka@example.invalid', '東京都サンプル区サンプル町5-1', 'サンプル銀行 普通 1000005', NULL,                      'pbkdf2_sha256$seed$not-a-real-hash', current_date - interval '9 years',  current_date - interval '6 years'),
  ('LAB-0006', '伊藤 健太', '090-0000-0016', 'kenta.ito@example.invalid',     '東京都サンプル区サンプル町6-1', 'サンプル銀行 普通 1000006', NULL,                      'pbkdf2_sha256$seed$not-a-real-hash', current_date - interval '10 years', current_date - interval '8 years');

-- アプリ接続ロール：受付（INSERT）・管理画面の閲覧（SELECT）・保存期間処理（DELETE）に使う
GRANT CONNECT ON DATABASE lab_reception TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT, INSERT, DELETE ON lab_staff TO lab_app;
GRANT SELECT, INSERT ON lab_retention_runs TO lab_app;
GRANT USAGE ON SEQUENCE lab_staff_staff_id_seq, lab_retention_runs_run_id_seq TO lab_app;
