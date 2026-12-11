#!/usr/bin/env bash
# solution（多層修正済みの構成）で、4つの層の修正をそれぞれ独立に確かめる。
# どの層の修正を1つ戻しても、その層の検査で終了コード 1 になる。正常系（受付・管理トークンでの利用・
# 期限内のログ・DB の保存期間処理）が壊れていても失敗にする。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22300}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-log-portal-lab"
ADMIN_TOKEN="demo_admin_token_change_me"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
TAG="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"

fail() { echo "FAIL: $*" >&2; exit 1; }

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_reception -v ON_ERROR_STOP=1 -t -A -c "$1"
}

# アプリのコンテナの中で、操作ログのディレクトリにあるファイルを全部読んで JSON で出す（権限も一緒に）
read_logs() {
  docker compose exec -T app python3 - <<'PY'
import json, os, stat
from datetime import datetime, timezone
root = os.environ.get("LAB_LOG_DIR", "/var/log/lab_portal")
files, modes = {}, {}
for dp, _dn, fn in os.walk(root):
    for f in fn:
        p = os.path.join(dp, f)
        with open(p, "rb") as fh:
            files[os.path.relpath(p, root)] = fh.read().decode("utf-8", "replace")
        modes[os.path.relpath(p, root)] = oct(stat.S_IMODE(os.stat(p).st_mode))
print(json.dumps({
    "root": root,
    "utc_today": datetime.now(timezone.utc).date().isoformat(),
    "dir_mode": oct(stat.S_IMODE(os.stat(root).st_mode)),
    "files": files,
    "modes": modes,
}, ensure_ascii=False))
PY
}

retention_runs() {
  local n
  n="$(psql_q "SELECT count(*) FROM lab_retention_runs;")"
  [[ "$n" =~ ^[0-9]+$ ]] || fail "cannot read lab_retention_runs (${n})"
  echo "$n"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-log-portal-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}"

# 保存期間処理が少なくとも1回動き、起動時の古い履歴の削除が終わるのを待つ
first_runs=0
for _ in $(seq 1 30); do
  first_runs="$(retention_runs)"
  (( first_runs >= 1 )) && break
  sleep 1
done
(( first_runs >= 1 )) || fail "retention job never ran"

echo "=== [1] Layer 1 (code): operation logs keep the event but no applicant values ==="
read_logs > "$TMP_DIR/logs_before.json"
python3 - "$TAG" "$TMP_DIR" <<'PY'
import json, pathlib, sys
tag, tmp = sys.argv[1], pathlib.Path(sys.argv[2])
ok = {
    "full_name": f"山田 検証{tag}",
    "phone": "090-0000-0051",
    "email": f"verify-{tag}@example.invalid",
    "address": f"東京都サンプル区検証町{tag}",
    "bank_account": f"サンプル銀行 普通 V{tag}",
    "password": f"Pw-verify-{tag}",
    "emergency_contact": f"山田 家族 緊急{tag}",
}
bad = {
    "full_name": f"佐藤 拒否{tag}",
    "phone": "090-0000-0052",
    "email": f"reject-{tag}@example.invalid",
    "address": f"東京都サンプル区拒否町{tag}",
    "bank_account": f"サンプル銀行 普通 X{tag}",
    "password": "",
}
(tmp / "ok.json").write_text(json.dumps(ok, ensure_ascii=False), encoding="utf-8")
(tmp / "bad.json").write_text(json.dumps(bad, ensure_ascii=False), encoding="utf-8")
(tmp / "markers.json").write_text(json.dumps([
    ok["full_name"], ok["phone"], ok["email"], ok["address"], ok["bank_account"], ok["password"], ok["emergency_contact"],
    bad["full_name"], bad["phone"], bad["email"], bad["address"], bad["bank_account"],
    f"verify-{tag}", f"reject-{tag}", f"V{tag}", f"X{tag}", f"緊急{tag}",
    f"broken-{tag}@example.invalid", f"broken-{tag}",
    f"list-{tag}@example.invalid", f"list-{tag}",
], ensure_ascii=False), encoding="utf-8")
PY
code_ok="$(curl -sS -o "$TMP_DIR/ok_resp.json" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary @"$TMP_DIR/ok.json" "${BASE_URL}/api/apply")"
code_bad="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary @"$TMP_DIR/bad.json" "${BASE_URL}/api/apply")"
code_json="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary "{\"email\": \"broken-${TAG}@example.invalid\"" "${BASE_URL}/api/apply")"
code_list="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary "[\"list-${TAG}@example.invalid\"]" "${BASE_URL}/api/apply")"
[[ "$code_ok" == "201" ]] || fail "expected 201 for a valid application, got ${code_ok}"
[[ "$code_bad" == "422" ]] || fail "expected 422 for a missing password, got ${code_bad}"
[[ "$code_json" == "400" ]] || fail "expected 400 for broken JSON, got ${code_json}"
[[ "$code_list" == "400" ]] || fail "expected 400 for a non-object JSON body, got ${code_list}"
ref="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("registration_ref",""))' "$TMP_DIR/ok_resp.json")"
[[ "$ref" =~ ^REG-[0-9A-F]{8}$ ]] || fail "unexpected registration_ref '${ref}'"

stored="$(psql_q "SELECT count(*) FROM lab_staff WHERE registration_ref = '${ref}' AND email = 'verify-${TAG}@example.invalid' AND password_hash LIKE 'pbkdf2_sha256\$%' AND password_hash NOT LIKE '%Pw-verify-${TAG}%';")"
[[ "$stored" == "1" ]] || fail "the valid application was not stored as expected (rows=${stored})"

read_logs > "$TMP_DIR/logs_after.json"
docker compose logs --no-color app gateway > "$TMP_DIR/container_logs.txt" 2>&1
python3 - "$ref" "$TMP_DIR/logs_before.json" "$TMP_DIR/logs_after.json" "$TMP_DIR/markers.json" "$TMP_DIR/container_logs.txt" <<'PY'
import json, pathlib, re, sys
ref = sys.argv[1]
before = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
after = json.loads(pathlib.Path(sys.argv[3]).read_text(encoding="utf-8"))
markers = json.loads(pathlib.Path(sys.argv[4]).read_text(encoding="utf-8"))
container_logs = pathlib.Path(sys.argv[5]).read_text(encoding="utf-8", errors="replace")

old_lines = {ln for t in before["files"].values() for ln in t.splitlines()}
new_lines = [ln for t in after["files"].values() for ln in t.splitlines() if ln not in old_lines]
everything = "\n".join(after["files"].values())

leaked = [m for m in markers if m in everything]
if leaked:
    sys.exit(f"FAIL: applicant values found in operation logs: {leaked}")
leaked_c = [m for m in markers if m in container_logs]
if leaked_c:
    sys.exit(f"FAIL: applicant values found in container stdout/stderr: {leaked_c}")

ref_lines = [ln for ln in new_lines if ref in ln]
if len(ref_lines) != 1:
    sys.exit(f"FAIL: expected exactly 1 new log line for {ref}, got {len(ref_lines)}")
entry = json.loads(ref_lines[0])
if entry.get("result") != "accepted" or entry.get("event") != "apply_submit":
    sys.exit(f"FAIL: unexpected accepted log entry {entry}")
if "request_body" in entry or re.search(r"090-0000-\d{4}|@example\.invalid", ref_lines[0]):
    sys.exit(f"FAIL: the accepted log entry still carries input values: {ref_lines[0]}")
rejected_lines = [ln for ln in new_lines if ref not in ln]
rejected = [json.loads(ln) for ln in rejected_lines]
if len(rejected) != 3 or any(e.get("result") != "rejected" for e in rejected):
    sys.exit(f"FAIL: expected 3 new rejected entries (422, 400, 400), got {rejected}")
for ln, e in zip(rejected_lines, rejected):
    if "request_body" in e or re.search(r"090-0000-\d{4}|@example\.invalid", ln):
        sys.exit(f"FAIL: a rejected log entry still carries input values: {ln}")
if after["dir_mode"] != "0o700":
    sys.exit(f"FAIL: log directory mode is {after['dir_mode']}, expected 0o700")
today_files = [n for n, t in after["files"].items() if ref in t]
if any(after["modes"][n] != "0o600" for n in today_files):
    sys.exit(f"FAIL: today's log file mode is {[after['modes'][n] for n in today_files]}, expected 0o600")
print(f"PASS [1]: {len(markers)} applicant values absent from logs and container output; the operation is still recorded by {ref}; 3 rejections recorded without values; dir 0700 / file 0600.")
PY

echo "=== [2] Layer 2 (operations): the periodic retention job removes logs older than 90 days, keeps the rest ==="
psql_q "INSERT INTO lab_staff (registration_ref, full_name, phone, email, address, bank_account, password_hash, contract_start, last_worked_on) VALUES
  ('PROBE-OLD-${TAG}', '検証 古い', '090-0000-0061', 'old-${TAG}@example.invalid', '東京都サンプル区', 'サンプル銀行 普通 0000061', 'x', current_date - interval '8 years', current_date - interval '5 years' - interval '1 day'),
  ('PROBE-NEW-${TAG}', '検証 新しい', '090-0000-0062', 'new-${TAG}@example.invalid', '東京都サンプル区', 'サンプル銀行 普通 0000062', 'x', current_date - interval '6 years', current_date - interval '5 years' + interval '1 day');" > /dev/null
docker compose exec -T app python3 - "$TAG" > "$TMP_DIR/probes.json" <<'PY'
import json, os, sys
from datetime import datetime, timedelta, timezone
root = os.environ.get("LAB_LOG_DIR", "/var/log/lab_portal")
tag = sys.argv[1]
today = datetime.now(timezone.utc).date()
out = {"today": today.isoformat(), "probes": {}}
for off in (400, 91, 90, 89, 1):
    d = today - timedelta(days=off)
    p = os.path.join(root, f"operation-{d:%Y%m%d}.jsonl")
    marker = f"probe-{tag}-d{off}"
    with open(p, "a", encoding="utf-8") as f:
        f.write(json.dumps({"ts": f"{d.isoformat()}T09:00:00+00:00", "event": "lab_probe", "request_id": marker}) + "\n")
    ts = datetime(d.year, d.month, d.day, 9, tzinfo=timezone.utc).timestamp()
    os.utime(p, (ts, ts))
    out["probes"][str(off)] = marker
# 日付を読めない名前のファイルは保存期間処理の対象外（消さない）
other = os.path.join(root, "operation-notes.txt")
with open(other, "w", encoding="utf-8") as f:
    f.write(f"probe-{tag}-other\n")
out["probes"]["other"] = f"probe-{tag}-other"
print(json.dumps(out))
PY
start_runs="$(retention_runs)"
waited=0
for _ in $(seq 1 30); do
  if (( $(retention_runs) >= start_runs + 2 )); then waited=1; break; fi
  sleep 1
done
[[ "$waited" -eq 1 ]] || fail "retention job did not run twice after the probes were written (not periodic?)"
read_logs > "$TMP_DIR/logs_ret.json"
db_old="$(psql_q "SELECT count(*) FROM lab_staff WHERE registration_ref IN ('PROBE-OLD-${TAG}', 'LAB-0005', 'LAB-0006');")"
db_new="$(psql_q "SELECT count(*) FROM lab_staff WHERE registration_ref IN ('PROBE-NEW-${TAG}', 'LAB-0001', 'LAB-0003');")"
logs_deleted_total="$(psql_q "SELECT coalesce(sum(logs_deleted), 0) FROM lab_retention_runs;")"
python3 - "$TMP_DIR/probes.json" "$TMP_DIR/logs_ret.json" "$db_old" "$db_new" "$logs_deleted_total" <<'PY'
import json, pathlib, re, sys
from datetime import date, timedelta
probes = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
logs = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
db_old, db_new, logs_deleted_total = int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
today_before = date.fromisoformat(probes["today"])
today_after = date.fromisoformat(logs["utc_today"])
utc_rolled = today_after > today_before
everything = "\n".join(logs["files"].values())
p = probes["probes"]
gone = {k: p[k] not in everything for k in ("400", "91")}
kept_keys = ("89", "1", "other") if utc_rolled else ("90", "89", "1", "other")
kept = {k: p[k] in everything for k in kept_keys}
if not all(gone.values()):
    sys.exit(f"FAIL: logs older than 90 days were not removed: {gone}")
if not all(kept.values()):
    sys.exit(f"FAIL: logs within the retention period (or undated) were removed: {kept}")
cutoff = today_after - timedelta(days=90)
for name in logs["files"]:
    m = re.fullmatch(r"operation-(\d{8})\.jsonl", name)
    if m and date(int(m.group(1)[:4]), int(m.group(1)[4:6]), int(m.group(1)[6:])) < cutoff:
        sys.exit(f"FAIL: an expired log file remains: {name}")
if "operation-20150913.jsonl" in logs["files"]:
    sys.exit("FAIL: the 2015-09-13 history file remains")
if logs_deleted_total <= 0:
    sys.exit("FAIL: lab_retention_runs never recorded a deleted log file")
if db_old != 0 or db_new != 3:
    sys.exit(f"FAIL: DB retention broken (expired rows left={db_old}, rows within 5 years kept={db_new}/3)")
kept_label = "-89/-1 days (UTC midnight rollover detected)" if utc_rolled else "-90/-89/-1 days"
print(f"PASS [2]: boundary -91/-400 days removed, {kept_label} and an undated file kept; history from 2015-09-13 gone"
      f" ({logs_deleted_total} files deleted in total); DB 5-year retention still removes only expired rows.")
PY

echo "=== [3] Layer 3 (component): the admin component is the fixed version and the bypass is gone ==="
set +e
python3 ops/check_components.py > "$TMP_DIR/inv.txt" 2>&1
inv_rc=$?
set -e
[[ "$inv_rc" -eq 0 ]] || fail "check_components.py exited ${inv_rc}: $(cat "$TMP_DIR/inv.txt")"
grep -qx 'OK lab_srvadmin 1.2.3' "$TMP_DIR/inv.txt" || fail "inventory output: $(cat "$TMP_DIR/inv.txt")"
docker compose exec -T app python3 - > "$TMP_DIR/admin_local.json" <<'PY'
import json, os, urllib.error, urllib.request
tok = os.environ["LAB_ADMIN_TOKEN"]
def get(path, headers):
    req = urllib.request.Request(f"http://127.0.0.1:8000{path}", headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=4) as r:
            return [r.status, r.read().decode("utf-8", "replace")]
    except urllib.error.HTTPError as e:
        return [e.code, e.read().decode("utf-8", "replace")]
out = {"bypass": [], "legit": {}}
attempts = [
    ("none", {}),
    ("debug_1", {"X-Admin-Debug": "1"}),
    ("debug_true", {"X-Admin-Debug": "true"}),
    ("debug_lower", {"x-admin-debug": "1"}),
    ("debug_wrong_token", {"X-Admin-Debug": "1", "Authorization": "Bearer wrong-token"}),
    ("empty_bearer", {"Authorization": "Bearer "}),
    ("raw_token", {"Authorization": tok}),
    ("token_prefix", {"Authorization": "Bearer " + tok[:-1]}),
]
for path in ("/srvadmin/status", "/srvadmin/staff", "/srvadmin/logs"):
    for label, hdr in attempts:
        st, body = get(path, hdr)
        out["bypass"].append([path, label, st, body[:200]])
for path in ("/srvadmin/status", "/srvadmin/staff", "/srvadmin/logs"):
    out["legit"][path] = get(path, {"Authorization": f"Bearer {tok}"})
print(json.dumps(out, ensure_ascii=False))
PY
python3 - "$TMP_DIR/admin_local.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
for path, label, st, body in d["bypass"]:
    if st != 401 or json.loads(body) != {"detail": "admin_auth_required"}:
        sys.exit(f"FAIL: {path} [{label}] expected 401 admin_auth_required, got {st} {body}")
st, body = d["legit"]["/srvadmin/status"]
if st != 200 or json.loads(body) != {"component": "lab_srvadmin", "version": "1.2.3"}:
    sys.exit(f"FAIL: legitimate admin status failed: {st} {body[:200]}")
st, body = d["legit"]["/srvadmin/staff"]
if st != 200 or "山田 太郎" not in body:
    sys.exit(f"FAIL: legitimate admin staff list failed: {st}")
st, body = d["legit"]["/srvadmin/logs"]
if st != 200 or "operation-" not in body:
    sys.exit(f"FAIL: legitimate admin log list failed: {st}")
print(f"PASS [3]: inventory OK (lab_srvadmin 1.2.3); {len(d['bypass'])} bypass attempts inside the app got 401; the admin token still works (status/staff/logs = 200).")
PY

echo "=== [4] Layer 4 (configuration): the admin API is unreachable through the public gateway ==="
python3 - "$PORT" "$ADMIN_TOKEN" <<'PY'
import http.client, json, sys
port, tok = int(sys.argv[1]), sys.argv[2]
def req(method, path, headers=None, body=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        return r.status, r.read().decode("utf-8", "replace")
    finally:
        c.close()
hdr = {"Authorization": f"Bearer {tok}", "X-Admin-Debug": "1"}
paths = ["/srvadmin/status", "/srvadmin/staff", "/srvadmin/logs", "/srvadmin/logs/operation-20150913.jsonl",
         "//srvadmin/status", "/./srvadmin/status", "/srvadmin%2Fstatus", "/%73rvadmin/status",
         "/api/../srvadmin/staff", "/srvadmin/", "/srvadmin"]
for p in paths:
    st, body = req("GET", p, hdr)
    if st != 404 or "lab_srvadmin" in body or "山田" in body or "admin_" in body:
        sys.exit(f"FAIL: gateway {p} expected nginx 404, got {st} {body[:120]}")
st, body = req("GET", "/")
if st != 200 or "<form" not in body:
    sys.exit(f"FAIL: public form page broken: {st}")
st, body = req("GET", "/ready")
if st != 200 or json.loads(body).get("service") != "jusnity-log-portal-lab":
    sys.exit(f"FAIL: /ready broken via gateway: {st}")
st, _ = req("GET", "/api/apply")
if st not in (403, 405):
    sys.exit(f"FAIL: GET /api/apply expected 403/405, got {st}")
print(f"PASS [4a]: {len(paths)} admin path variants (with a valid token) got 404 at the gateway; /, /ready work.")
PY

# 公開の入口の後ろ（同じネットワークのゲートウェイのコンテナ）からアプリへ直接行っても、管理 API はループバック以外を拒む
set +e
docker compose exec -T gateway wget -q -O - "http://app:8000/ready" > "$TMP_DIR/gw_ready.txt" 2> "$TMP_DIR/gw_ready.err"
ready_rc=$?
docker compose exec -T gateway wget -O - --header "Authorization: Bearer ${ADMIN_TOKEN}" "http://app:8000/srvadmin/status" > "$TMP_DIR/gw_admin.txt" 2> "$TMP_DIR/gw_admin.err"
admin_rc=$?
set -e
[[ "$ready_rc" -eq 0 ]] && grep -q "${SERVICE_ID}" "$TMP_DIR/gw_ready.txt" || fail "positive control: gateway container could not reach app:8000/ready (rc=${ready_rc}: $(cat "$TMP_DIR/gw_ready.err"))"
[[ "$admin_rc" -ne 0 ]] && grep -q "403" "$TMP_DIR/gw_admin.err" && [[ ! -s "$TMP_DIR/gw_admin.txt" ]] || fail "expected 403 for app:8000/srvadmin from a non-loopback peer (rc=${admin_rc}: $(cat "$TMP_DIR/gw_admin.err") $(cat "$TMP_DIR/gw_admin.txt"))"

app_cid="$(docker compose ps -q app)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
[[ -n "$app_cid" && -n "$db_cid" && -n "$gw_cid" ]] || fail "could not resolve container ids"
python3 - "$app_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
app_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True))
if any(v for v in ports(app_cid).values()):
    sys.exit(f"FAIL: app has published host ports: {ports(app_cid)}")
if any(v for v in ports(db_cid).values()):
    sys.exit(f"FAIL: db has published host ports: {ports(db_cid)}")
gw = ports(gw_cid)
b = gw.get("8080/tcp") or []
others = {k: v for k, v in gw.items() if k != "8080/tcp" and v}
if others or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {gw}")
PY
pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
[[ "$pid1_uid" =~ ^[0-9]+$ && "$pid1_uid" != "0" ]] || fail "app PID 1 runs as uid '${pid1_uid}' (expected non-root)"
echo "PASS [4b]: app:8000/srvadmin answers 403 to a non-loopback peer (while /ready answers 200); only the gateway publishes 127.0.0.1:${PORT}; app PID 1 uid=${pid1_uid}."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
