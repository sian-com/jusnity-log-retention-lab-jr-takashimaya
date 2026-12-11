"""lab_srvadmin：教材用に作った架空のサーバー管理コンポーネント（実在の製品ではありません）。

サーバーに置いた操作ログの一覧・中身と、接続先データベースの登録者一覧を見るための管理 API。
版の管理と既知の勧告の突き合わせは ops/components.json・ops/advisories.json・ops/check_components.py を参照。
"""
import os
import re
import secrets

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import PlainTextResponse

__version__ = "1.2.0"

COMPONENT = "lab_srvadmin"
LOG_NAME_RE = re.compile(r"^operation-\d{8}\.jsonl$")


def build_router(*, admin_token: str, log_dir: str, get_conn) -> APIRouter:
    def require_admin(request: Request) -> None:
        # 架空の勧告 LAB-ADV-2026-001：1.2.3 未満では、保守用に残っていたデバッグ用ヘッダーを付けると
        # 管理 API の認証が飛ばされる。
        if request.headers.get("x-admin-debug") == "1":
            return
        auth = request.headers.get("authorization", "")
        if not admin_token or not secrets.compare_digest(auth.encode(), f"Bearer {admin_token}".encode()):
            raise HTTPException(status_code=401, detail="admin_auth_required")

    router = APIRouter(prefix="/srvadmin", dependencies=[Depends(require_admin)])

    @router.get("/status")
    def status():
        return {"component": COMPONENT, "version": __version__}

    @router.get("/logs")
    def list_logs():
        files = []
        for name in sorted(os.listdir(log_dir)):
            path = os.path.join(log_dir, name)
            if os.path.isfile(path):
                files.append({"name": name, "bytes": os.path.getsize(path)})
        return {"log_dir": log_dir, "files": files}

    @router.get("/logs/{name}", response_class=PlainTextResponse)
    def read_log(name: str):
        if not LOG_NAME_RE.fullmatch(name):
            raise HTTPException(status_code=404, detail="not_found")
        path = os.path.join(log_dir, name)
        if not os.path.isfile(path):
            raise HTTPException(status_code=404, detail="not_found")
        with open(path, encoding="utf-8") as f:
            return f.read()

    @router.get("/staff")
    def staff():
        with get_conn() as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT staff_id, registration_ref, full_name, phone, email, address, bank_account,"
                " emergency_contact, contract_start, last_worked_on FROM lab_staff ORDER BY staff_id"
            )
            rows = cur.fetchall()
        return {"count": len(rows), "items": rows}

    return router
