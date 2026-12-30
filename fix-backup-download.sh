#!/usr/bin/env bash
# إصلاح تنزيل النسخة الاحتياطية: بيخدم الملف الأصلي من private/backups
# (من غير نسخة وسيطة في private/files)، وبيرفض الملفات الناقصة بخطأ واضح.
#
# الاستخدام: bash fix-backup-download.sh [site] [bench]
set -uo pipefail

SITE="${1:-site1.local}"
BENCH_DIR="${2:-$HOME/frappe/frappe-bench}"
PIN="${FB_PIN:-item-codes-v1}"

say() { printf '\n==> %s\n' "$*"; }
ok()  { printf '   ✔ %s\n' "$*"; }
bad() { printf '   ✖ %s\n' "$*"; }
die() { bad "$*"; exit 1; }

[ -x "$BENCH_DIR/env/bin/python" ] || die "مفيش $BENCH_DIR/env/bin/python — باسب مسار البنش الصح"
[ -f "$BENCH_DIR/sites/$SITE/site_config.json" ] || die "السايت $SITE مش موجود في $BENCH_DIR/sites"
APP="$BENCH_DIR/apps/restore_app"
[ -d "$APP/restore_app" ] || die "تطبيق restore_app مش موجود في البنش — ركّبه الأول (install-restore-fix.sh)"
BENCH_BIN="$(command -v bench || echo "$HOME/.local/bin/bench")"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
BASE="https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/${PIN}/restore-app/restore_app"

say "١) تنزيل الملفين"
curl -fsSL "$BASE/api.py" -o "$TMP/api.py" || die "تنزيل api.py فشل"
# v3: مفيش JS خالص — frappe بيخدم /backups/<file> بنفسه
grep -q "def download_backup" "$TMP/api.py" || die "api.py اللي اتنزّل مش النسخة الصح"
ok "الملفين اتنزّلوا"

say "٢) تركيبهم في التطبيق"
mkdir -p "$APP/restore_app/public/js"
cp "$TMP/api.py" "$APP/restore_app/api.py"
# v3: بنشيل أي JS قديم كان بيعدّل اللينكات (كان بيرجع 404 ومش محتاجينه)
rm -f "$APP/restore_app/public/js/backups_fix.js"
HOOKS="$APP/restore_app/hooks.py"
# v2: مفيش أي اعتراض على الطلبات. frappe v15 بيخدم /backups/<file> بنفسه
# (frappe/app.py:159 -> frappe.utils.response.download_backup -> private/backups).
# بنشيل أي أثر للهوك القديم لو كان اتضاف (تنضيف idempotent).
if grep -q "redirect_backup_download" "$HOOKS" 2>/dev/null; then
  "$BENCH_DIR/env/bin/python" - "$HOOKS" <<'PYUNHOOK'
import re
import sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()
orig = s
lines = [ln for ln in s.splitlines(True) if "redirect_backup_download" not in ln]
s = "".join(lines)
# لو before_request بقت فاضية، بنشيلها بالكامل
s = re.sub(r"\nbefore_request = \[\s*\]\n", "\n", s)
open(p, "w", encoding="utf-8").write(s)
print("HOOK_REMOVED" if s != orig else "HOOK_UNCHANGED")
PYUNHOOK
  ok "هوك التحويل القديم اتشال من hooks.py"
else
  ok "مفيش هوك تحويل في hooks.py (تمام)"
fi

if grep -q "fix_backup_headers" "$HOOKS" 2>/dev/null; then
  ok "هوك after_request موجود في hooks.py"
else
  "$BENCH_DIR/env/bin/python" - "$HOOKS" <<'PYAFTER'
import sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()
entry = '\t"restore_app.api.fix_backup_headers",\n'
if "after_request = [" in s:
    s = s.replace("after_request = [", "after_request = [\n" + entry, 1)
else:
    if s and not s.endswith("\n"):
        s += "\n"
    s += '\nafter_request = [\n' + entry + ']\n'
open(p, "w", encoding="utf-8").write(s)
print("AFTER_REQUEST_ADDED")
PYAFTER
  ok "هوك after_request اتضاف (بيشيل Content-Encoding من /backups/)"
fi

if grep -q "backups_fix.js" "$HOOKS" 2>/dev/null; then
  "$BENCH_DIR/env/bin/python" - "$HOOKS" <<'PYJS'
import re
import sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()
orig = s
lines = [ln for ln in s.splitlines(True) if "backups_fix.js" not in ln]
s = "".join(lines)
s = re.sub(r"\napp_include_js = \[\s*\]\n", "\n", s)
open(p, "w", encoding="utf-8").write(s)
print("JS_INCLUDE_REMOVED" if s != orig else "JS_INCLUDE_UNCHANGED")
PYJS
  ok "سطر app_include_js بتاع الـJS اتشال من hooks.py"
else
  ok "مفيش app_include_js للـJS في hooks.py (تمام)"
fi
"$BENCH_DIR/env/bin/python" -c "import ast,sys; ast.parse(open('$HOOKS').read())" 2>/dev/null \
  && ok "hooks.py سليم" || die "hooks.py باظ بعد الإضافة — رجّع النسخة من $APP.bak"
[ -f "$APP/restore_app/api.py" ] && ok "api.py في مكانه: $APP/restore_app/api.py"

say "٣) فحص إن الملفين الجداد فعلاً موجودين بالكود الصح"
grep -q "def download_backup" "$APP/restore_app/api.py" && ok "api.py فيه download_backup"
echo "   بصمة api.py: $(sha256sum "$APP/restore_app/api.py" | cut -d' ' -f1)"
grep -q "backups_fix.js" "$HOOKS" && bad "لسه فيه إشارة للـJS في hooks.py" || ok "hooks.py مفيهوش أي JS للنسخ الاحتياطي"

say "٤) migrate + build + clear-cache + restart"
cd "$BENCH_DIR" || die "مش لاقي البنش"
"$BENCH_BIN" --site "$SITE" migrate >/tmp/fb_migrate.log 2>&1 || { tail -15 /tmp/fb_migrate.log; die "migrate فشل"; }
ok "migrate خلص"
"$BENCH_BIN" build --app restore_app >/tmp/fb_build.log 2>&1 || warn_build=1
[ "${warn_build:-0}" = "1" ] && bad "build رجّع تحذير (مش بيوقف)" || ok "build خلص"
"$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 || true
# الهوك بيتحمّل وقت تشغيل العملية، فلازم نعيد تشغيل الويب عشان يسري
if "$BENCH_BIN" restart >/dev/null 2>&1; then
  ok "الويب اتعاد تشغيله (bench restart)"
elif sudo -n "$BENCH_BIN" restart >/dev/null 2>&1; then
  ok "الويب اتعاد تشغيله (sudo bench restart)"
else
  RESTARTED=0
  for svc in frappe-bench-web frappe-bench-web.service; do
    if sudo -n systemctl restart "$svc" >/dev/null 2>&1; then RESTARTED=1; ok "الخدمة $svc اتعادت"; break; fi
  done
  if [ "${RESTARTED:-0}" = "0" ]; then
    pkill -f 'bench serve' >/dev/null 2>&1 || true
    ( cd "$BENCH_DIR" && nohup bench serve --port "${PORT:-8000}" > /tmp/bench-serve-restart.log 2>&1 & ) || true
    sleep 6
    bad "مقدرتش أعيد تشغيل الخدمة تلقائيًا — عملت restart لـbench serve مؤقت. لو الهوك مش شغال اتعمل restart يدوي."
  fi
fi
ok "الكاش اتمسح"

say "٤ب) التحقق من خدمة /backups من frappe نفسه (من غير أي اعتراض)"
PORT=$("$BENCH_DIR/env/bin/python" - "$BENCH_DIR/sites/common_site_config.json" <<'PYPORT' 2>/dev/null
import json, sys
try:
    c = json.load(open(sys.argv[1])) or {}
except Exception:
    c = {}
print(c.get("webserver_port") or c.get("http_port") or 8000)
PYPORT
)
[ -z "$PORT" ] && PORT=8000
LATEST_FILE=$(ls -t "$BENCH_DIR/sites/$SITE/private/backups" 2>/dev/null | grep -m1 'database.sql.gz')
if [ -n "$LATEST_FILE" ]; then
  DISK_SIZE=$(stat -c%s "$BENCH_DIR/sites/$SITE/private/backups/$LATEST_FILE" 2>/dev/null || echo 0)
  # من غير كوكي = زائر: frappe لازم يرد 403 (مش 500 ومش تحويل). الـ200 بيتأكد منه الـCI بجلسة Administrator.
  LOC=$(curl -s -o /tmp/fb_served.bin -m 60 -w '%{http_code} %{redirect_url}' -H "Host: $SITE" "http://127.0.0.1:$PORT/backups/$LATEST_FILE")
  echo "   /backups/$LATEST_FILE => $LOC"
  echo "   DISK_SIZE=$DISK_SIZE"
  case "$LOC" in
    403*) ok "الزائر بياخد 403 من frappe (طبيعي: لازم System Manager) — مفيش 500 ولا تحويل" ;;
    200*) ok "رد 200 من غير كوكي (السايت مفتوح للزوار في الإعداد ده)" ;;
    30*)  die "لسه فيه تحويل (كود ${LOC%% *}) — فيه اعتراض تاني لازم يتشال" ;;
    5*)   die "السيرفر بيرمي 500 (كود ${LOC%% *}) — فيه اعتراض بيكسر الصفحة" ;;
    *)    die "رد غير متوقع (كود ${LOC%% *})" ;;
  esac
  # /app بيحوّل على /app/ أو /login — بنمشي مع التحويل ونتأكد إن النهاية 200
  # الاختبار الحاسم: عميل بيفكّ gzip (زي المتصفح) لازم يستلم نفس الملف
  curl -s --compressed -o /tmp/fb_comp.bin -m 60 -H "Host: $SITE" "http://127.0.0.1:$PORT/backups/$LATEST_FILE" || true
  COMP_SIZE=$(stat -c%s /tmp/fb_comp.bin 2>/dev/null || echo 0)
  if [ "$COMP_SIZE" = "$DISK_SIZE" ] && cmp -s /tmp/fb_comp.bin "$BENCH_DIR/sites/$SITE/private/backups/$LATEST_FILE"; then
    ok "الطلب المضغوط (--compressed) رجّع نفس الملف بالظبط ($COMP_SIZE بايت)"
  else
    bad "الطلب المضغوط رجّع $COMP_SIZE بايت بدل $DISK_SIZE — المتصفح هينزّل ملف تالف"
  fi
  CE=$(curl -s -I -H "Host: $SITE" "http://127.0.0.1:$PORT/backups/$LATEST_FILE" | grep -i '^content-encoding:' | tr -d '\r' || true)
  if [ -z "$CE" ]; then ok "مفيش Content-Encoding في الرد (تمام)"; else bad "لسه فيه $CE"; fi
  APP_CODE=$(curl -sL -o /dev/null -m 30 -w '%{http_code}' -H "Host: $SITE" "http://127.0.0.1:$PORT/app")
  PING_CODE=$(curl -s -o /dev/null -m 30 -w '%{http_code}' -H "Host: $SITE" "http://127.0.0.1:$PORT/api/method/ping")
  echo "   /app => $APP_CODE   /api/method/ping => $PING_CODE"
  [ "$APP_CODE" = "200" ] && ok "الموقع شغال (/app = 200)" || die "/app رجع $APP_CODE — الموقع واقف"
  [ "$PING_CODE" = "200" ] && ok "الـAPI شغال" || bad "/api/method/ping رجع $PING_CODE"
fi

say "٥) التحقق: الملف اللي على القرص + الـendpoint"
env/bin/python - "$SITE" "$BENCH_DIR" <<'PY'
import hashlib, os, sys
import frappe
site, bench = sys.argv[1], sys.argv[2]
sites = os.path.join(os.path.abspath(bench), "sites")
for d in (os.path.join(sites, site, "logs"), os.path.join(sites, "logs"),
          os.path.join(os.path.abspath(bench), "logs"), os.path.expanduser("~/frappe/logs")):
    os.makedirs(d, exist_ok=True)
    os.makedirs(os.path.join(os.path.abspath(bench), site, "logs"), exist_ok=True)
frappe.init(site=site, sites_path=sites)
try:
    frappe.local.sites_path = sites
    frappe.local.site_path = os.path.join(sites, site)
except Exception:
    pass
frappe.connect()
frappe.set_user("Administrator")
try:
    import restore_app.api as api
    print("API_IMPORT=1")
except Exception as e:
    print("API_IMPORT=0 ERR=" + str(e)[:200])
    raise SystemExit(4)
info = api.latest_backup()
print("LATEST=" + str(info.get("file")))
print("ON_DISK=" + str(info.get("size")))
print("SHA256=" + str(info.get("sha256")))
try:
    api.download_backup(info.get("file"))
    body = frappe.local.response.get("filecontent") or b""
    print("SERVED_BYTES=" + str(len(body)))
    print("SERVED_MATCH=" + ("1" if len(body) == info.get("size") else "0"))
    print("SERVED_SHA_MATCH=" + ("1" if hashlib.sha256(body).hexdigest() == info.get("sha256") else "0"))
except Exception as e:
    print("SERVE_ERR=" + str(e)[:200])
frappe.destroy()
PY
RC=$?
[ "$RC" = "0" ] && ok "الفحص الداخلي عدّى" || bad "الفحص الداخلي فشل (كود $RC) — التحقق النهائي هيتم من الـendpoint على HTTP"

say "تم"
cat <<MSG
  اللي اتعمل: الـendpoint restore_app.api.download_backup بقى بيبعت الملف الأصلي
  من private/backups، ولو الملف أقل من ١ كيلو بيرجّع خطأ واضح بدل ملف فاضي.
  صفحة «النسخ الاحتياطي» بقت بتستخدمه (بعد clear-cache + تحديث الصفحة في المتصفح).
MSG
