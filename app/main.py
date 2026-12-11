"""教材用の架空アルバイト応募受付ポータル（solution：多層修正済みの構成）。

実在のシステムを再現したものではありません。公表された構造（利用者の操作を記録する
個人情報入りのログが長期間残っていたこと、サーバーに導入した管理用ソフトウェアの脆弱性が
悪用された可能性）を、架空データだけで学ぶための最小構成です。
"""
import hashlib
import json
import os
import re
import secrets
import threading
import time
from contextlib import asynccontextmanager
from datetime import date, datetime, timedelta, timezone

import psycopg
from psycopg.rows import dict_row
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import HTMLResponse

from vendor.lab_srvadmin import build_router

SERVICE_ID = "jusnity-log-portal-lab"
VARIANT = "hardened-solution"

DATABASE_URL = os.environ["DATABASE_URL"]
LOG_DIR = os.environ.get("LAB_LOG_DIR", "/var/log/lab_portal")
DB_RETENTION_YEARS = int(os.environ.get("LAB_DB_RETENTION_YEARS", "5"))
# 操作ログの保存期間（日）。この日数を過ぎた日付のログファイルを保存期間処理で消す。
LOG_RETENTION_DAYS = int(os.environ.get("LAB_LOG_RETENTION_DAYS", "90"))
RETENTION_INTERVAL_SEC = float(os.environ.get("LAB_RETENTION_INTERVAL_SEC", "3600"))
ADMIN_TOKEN = os.environ.get("LAB_ADMIN_TOKEN", "")

# 架空の操作ログの履歴は 2015-09-13 から始まる（教材の設定）。
LOG_HISTORY_START = date(2015, 9, 13)
REQUIRED_FIELDS = ("full_name", "phone", "email", "address", "bank_account", "password")
OPTIONAL_FIELDS = ("emergency_contact",)
MAX_FIELD_LEN = 200

SEED_PEOPLE = [
    ("山田 太郎", "090-0000-0011", "taro.yamada@example.invalid"),
    ("佐藤 花子", "090-0000-0012", "hanako.sato@example.invalid"),
    ("鈴木 一郎", "090-0000-0013", "ichiro.suzuki@example.invalid"),
    ("高橋 次郎", "090-0000-0014", "jiro.takahashi@example.invalid"),
    ("田中 美咲", "090-0000-0015", "misaki.tanaka@example.invalid"),
    ("伊藤 健太", "090-0000-0016", "kenta.ito@example.invalid"),
    ("渡辺 彩", "090-0000-0017", "aya.watanabe@example.invalid"),
    ("中村 翔", "090-0000-0018", "sho.nakamura@example.invalid"),
    ("小林 優子", "090-0000-0019", "yuko.kobayashi@example.invalid"),
    ("加藤 大輔", "090-0000-0020", "daisuke.kato@example.invalid"),
    ("吉田 真由", "090-0000-0021", "mayu.yoshida@example.invalid"),
    ("山本 誠", "090-0000-0022", "makoto.yamamoto@example.invalid"),
]

LOG_FILE_RE = re.compile(r"^operation-(\d{8})\.jsonl$")

# 新しく作るログファイルは実行ユーザーだけが読み書きできるようにする（0600）
os.umask(0o077)

_log_lock = threading.Lock()


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def hash_password(password: str) -> str:
    salt = secrets.token_hex(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt.encode(), 200_000).hex()
    return f"pbkdf2_sha256$200000${salt}${digest}"


def log_path_for(day: date) -> str:
    return os.path.join(LOG_DIR, f"operation-{day:%Y%m%d}.jsonl")


def write_operation_log(entry: dict) -> None:
    """受付サイトの操作ログ（1行1件の JSON、日付ごとのファイル）に追記する。"""
    os.makedirs(LOG_DIR, exist_ok=True)
    with _log_lock, open(log_path_for(utc_now().date()), "a", encoding="utf-8") as f:
        f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def field_summary(body: dict) -> dict:
    """操作ログに残すのは「どの項目が入力されたか」だけ。値（個人情報・パスワード）は書かない。"""
    known = REQUIRED_FIELDS + OPTIONAL_FIELDS
    return {"fields_present": [k for k in known if isinstance(body.get(k), str) and body[k].strip()]}


def purge_operation_logs(today: date) -> int:
    """日付が保存期間（today - LOG_RETENTION_DAYS 日）より前の操作ログファイルを消す。

    ちょうど期限の日のファイルは残す。ファイル名の日付を読めないものは消さない。
    """
    cutoff = today - timedelta(days=LOG_RETENTION_DAYS)
    deleted = 0
    for name in os.listdir(LOG_DIR):
        m = LOG_FILE_RE.fullmatch(name)
        if not m:
            continue
        try:
            day = datetime.strptime(m.group(1), "%Y%m%d").date()
        except ValueError:
            continue
        if day < cutoff:
            with _log_lock:
                os.remove(os.path.join(LOG_DIR, name))
            deleted += 1
    return deleted


def _next_13th(d: date) -> date:
    return date(d.year + 1, 1, 13) if d.month == 12 else date(d.year, d.month + 1, 13)


def seed_log_history() -> None:
    """2015-09-13 から毎月13日の架空の操作ログを置く（ログが空のときだけ）。"""
    os.makedirs(LOG_DIR, exist_ok=True)
    if any(n.startswith("operation-") for n in os.listdir(LOG_DIR)):
        return
    today = utc_now().date()
    day, i = LOG_HISTORY_START, 0
    while day < today:
        name, phone, email = SEED_PEOPLE[i % len(SEED_PEOPLE)]
        entry = {
            "ts": f"{day.isoformat()}T10:15:00+00:00",
            "event": "apply_submit",
            "path": "/api/apply",
            "result": "accepted",
            "registration_ref": f"REG-SEED{i:04d}",
            "request_body": {
                "full_name": name,
                "phone": phone,
                "email": email,
                "address": f"東京都サンプル区サンプル町{i % 9 + 1}-{i % 5 + 1}",
                "bank_account": f"サンプル銀行 普通 {2000000 + i:07d}",
                "password": f"demo-pass-{i:03d}",
                "emergency_contact": f"{name.split()[0]} 家族 090-0000-0099",
            },
        }
        path = log_path_for(day)
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")
        ts = datetime(day.year, day.month, day.day, 10, 15, tzinfo=timezone.utc).timestamp()
        os.utime(path, (ts, ts))
        day, i = _next_13th(day), i + 1


def run_retention_once() -> dict:
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "DELETE FROM lab_staff WHERE last_worked_on < current_date - make_interval(years => %s)",
            (DB_RETENTION_YEARS,),
        )
        db_deleted = cur.rowcount
        # 修正（層2）：データベースと同じ定期処理で、保存期間を過ぎた操作ログも消す。
        logs_deleted = purge_operation_logs(utc_now().date())
        cur.execute(
            "INSERT INTO lab_retention_runs (db_deleted, logs_deleted) VALUES (%s, %s)",
            (db_deleted, logs_deleted),
        )
    return {"db_deleted": db_deleted, "logs_deleted": logs_deleted}


def retention_loop(stop: threading.Event) -> None:
    """保存期間処理を一定間隔で動かす（LAB_RETENTION_INTERVAL_SEC 秒ごと）。"""
    while not stop.is_set():
        try:
            run_retention_once()
        except Exception as exc:  # 次の周期でやり直す
            print(f"retention run failed: {type(exc).__name__}", flush=True)
        stop.wait(RETENTION_INTERVAL_SEC)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    seed_log_history()
    stop = threading.Event()
    worker = threading.Thread(target=retention_loop, args=(stop,), daemon=True)
    worker.start()
    yield
    stop.set()


app = FastAPI(title="Lab Staff Reception Demo", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


def require_loopback(request: Request) -> None:
    """修正（層4）：管理 API はアプリのコンテナ内（ループバック）からだけ受け付ける。"""
    host = request.client.host if request.client else ""
    if host not in ("127.0.0.1", "::1"):
        raise HTTPException(status_code=403, detail="admin_api_local_only")


app.include_router(
    build_router(admin_token=ADMIN_TOKEN, log_dir=LOG_DIR, get_conn=get_conn),
    dependencies=[Depends(require_loopback)],
)


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT 1 AS ok")
        cur.fetchone()
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT}


FORM_HTML = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>アルバイト応募受付（教材用デモ）</title></head>
<body>
<h1>アルバイト応募受付（教材用デモ・架空）</h1>
<p>実在のサービスではありません。架空のデータだけを入力してください。</p>
<form id="apply">
  <label>氏名 <input name="full_name" value="山田 太郎"></label><br>
  <label>電話 <input name="phone" value="090-0000-0011"></label><br>
  <label>メール <input name="email" value="taro.yamada@example.invalid"></label><br>
  <label>住所 <input name="address" value="東京都サンプル区サンプル町1-1"></label><br>
  <label>振込口座 <input name="bank_account" value="サンプル銀行 普通 1000001"></label><br>
  <label>緊急連絡先 <input name="emergency_contact" value="山田 家族 090-0000-0031"></label><br>
  <label>パスワード <input name="password" type="password" value="demo-pass-000"></label><br>
  <button type="submit">登録する</button>
</form>
<pre id="out"></pre>
<script>
document.getElementById("apply").addEventListener("submit", async (e) => {
  e.preventDefault();
  const body = Object.fromEntries(new FormData(e.target).entries());
  const r = await fetch("/api/apply", {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(body)});
  document.getElementById("out").textContent = r.status + " " + await r.text();
});
</script>
</body></html>
"""


@app.get("/", response_class=HTMLResponse)
def form_page():
    return FORM_HTML


@app.post("/api/apply", status_code=201)
async def apply(request: Request):
    try:
        body = await request.json()
    except Exception:
        body = None
    if not isinstance(body, dict):
        write_operation_log({"ts": utc_now().isoformat(), "event": "apply_submit", "path": "/api/apply",
                             "result": "rejected", "reason": "invalid_json"})
        raise HTTPException(status_code=400, detail="invalid_json")

    missing = [k for k in REQUIRED_FIELDS if not isinstance(body.get(k), str) or not body[k].strip()]
    too_long = [k for k in REQUIRED_FIELDS + OPTIONAL_FIELDS if isinstance(body.get(k), str) and len(body[k]) > MAX_FIELD_LEN]
    if missing or too_long:
        # 修正（層1）：入力値は書かず、項目名と拒否の理由だけを残す
        write_operation_log({
            "ts": utc_now().isoformat(),
            "event": "apply_submit",
            "path": "/api/apply",
            "result": "rejected",
            "reason": "invalid_fields",
            "invalid_fields": missing + too_long,
            **field_summary(body),
        })
        raise HTTPException(status_code=422, detail={"error": "invalid_fields", "fields": missing + too_long})

    emergency = body.get("emergency_contact") if isinstance(body.get("emergency_contact"), str) else None
    ref = "REG-" + secrets.token_hex(4).upper()
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "INSERT INTO lab_staff (registration_ref, full_name, phone, email, address, bank_account,"
            " emergency_contact, password_hash, contract_start, last_worked_on)"
            " VALUES (%s, %s, %s, %s, %s, %s, %s, %s, current_date, current_date)",
            (ref, body["full_name"], body["phone"], body["email"], body["address"], body["bank_account"],
             emergency, hash_password(body["password"])),
        )

    # 修正（層1）：操作の記録は受付番号（個人を直接示さない識別子）で残し、入力値は書かない
    write_operation_log({
        "ts": utc_now().isoformat(),
        "event": "apply_submit",
        "path": "/api/apply",
        "result": "accepted",
        "registration_ref": ref,
        **field_summary(body),
    })
    return {"status": "accepted", "registration_ref": ref}
