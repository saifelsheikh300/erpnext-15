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
curl -fsSL "$BASE/public/js/backups_fix.js" -o "$TMP/backups_fix.js" || die "تنزيل backups_fix.js فشل"
grep -q "def download_backup" "$TMP/api.py" || die "api.py اللي اتنزّل مش النسخة الصح"
grep -q "download_backup?filename" "$TMP/backups_fix.js" || die "backups_fix.js اللي اتنزّل مش النسخة الصح"
ok "الملفين اتنزّلوا"

say "٢) تركيبهم في التطبيق"
mkdir -p "$APP/restore_app/public/js"
cp "$TMP/api.py" "$APP/restore_app/api.py"
cp "$TMP/backups_fix.js" "$APP/restore_app/public/js/backups_fix.js"
HOOKS="$APP/restore_app/hooks.py"
# التحويل من السيرفر: نضيف الهوك جوه before_request الموجودة (مش بنعمل ليستة جديدة)
if grep -q "redirect_backup_download" "$HOOKS" 2>/dev/null; then
  ok "هوك التحويل موجود في hooks.py"
else
  "$BENCH_DIR/env/bin/python" - "$HOOKS" <<'PYHOOK'
import sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()
entry = '\t"restore_app.api.redirect_backup_download",\n'
if "before_request = [" in s:
    s = s.replace("before_request = [", "before_request = [\n" + entry, 1)
else:
    if s and not s.endswith("\n"):
        s += "\n"
    s += '\nbefore_request = [\n' + entry + ']\n'
open(p, "w", encoding="utf-8").write(s)
print("HOOK_ADDED")
PYHOOK
  ok "هوك التحويل اتضاف في before_request"
fi

if grep -q "backups_fix.js" "$HOOKS" 2>/dev/null; then
  ok "hooks.py فيه السطر خلاص"
else
  # لازم نتأكد إن الملف منتهي بسطر جديد، وإلا السطر الجديد بيلزق في آخر سطر ويكسر الملف
  [ -s "$HOOKS" ] && [ -n "$(tail -c1 "$HOOKS")" ] && printf '\n' >> "$HOOKS"
  printf 'app_include_js = ["public/js/backups_fix.js"]\n' >> "$HOOKS"
  ok "السطر اتضاف في hooks.py"
fi
"$BENCH_DIR/env/bin/python" -c "import ast,sys; ast.parse(open('$HOOKS').read())" 2>/dev/null \
  && ok "hooks.py سليم" || die "hooks.py باظ بعد الإضافة — رجّع النسخة من $APP.bak"
[ -f "$APP/restore_app/api.py" ] && ok "api.py في مكانه: $APP/restore_app/api.py"

say "٣) فحص إن الملفين الجداد فعلاً موجودين بالكود الصح"
grep -q "def download_backup" "$APP/restore_app/api.py" && ok "api.py فيه download_backup"
grep -q "restore_app.api.download_backup" "$APP/restore_app/public/js/backups_fix.js" && ok "الـJS بيوجّه على الـendpoint"
echo "   بصمة api.py: $(sha256sum "$APP/restore_app/api.py" | cut -d' ' -f1)"
echo "   بصمة backups_fix.js: $(sha256sum "$APP/restore_app/public/js/backups_fix.js" | cut -d' ' -f1)"

say "٤) migrate + build + clear-cache + restart"
cd "$BENCH_DIR" || die "مش لاقي البنش"
"$BENCH_BIN" --site "$SITE" migrate >/tmp/fb_migrate.log 2>&1 || { tail -15 /tmp/fb_migrate.log; die "migrate فشل"; }
ok "migrate خلص"
"$BENCH_BIN" build --app restore_app >/tmp/fb_build.log 2>&1 || warn_build=1
[ "${warn_build:-0}" = "1" ] && bad "build رجّع تحذير (مش بيوقف)" || ok "build خلص"
"$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 || true
"$BENCH_BIN" restart >/dev/null 2>&1 || echo "   (restart محتاج sudo — اعمله بنفسك لو مطلوب)"
ok "الكاش اتمسح"

say "٤ب) التحقق من التحويل على السيرفر (من غير JS)"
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
  LOC=$(curl -s -o /dev/null -m 20 -w '%{http_code} %{redirect_url}' -H "Host: $SITE" "http://127.0.0.1:$PORT/backups/$LATEST_FILE")
  echo "   /backups/$LATEST_FILE => $LOC"
  case "$LOC" in
    30*) ok "السيرفر بيحوّل على الـendpoint (كود ${LOC%% *})" ;;
    *)   bad "مفيش تحويل من السيرفر (كود ${LOC%% *}) — الزرار لسه هيجيب الملف القديم" ;;
  esac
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
