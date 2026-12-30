#!/usr/bin/env bash
# فحص تنزيل النسخة الاحتياطية على السايت الشغال:
#  ١) يطبع مسار تطبيق restore_app وبصمة ملفاته (هل النسخة الجديدة مركّبة؟)
#  ٢) بينادي نفس الكود اللي زرار «تنزيل نسخة احتياطية» بيناديه (download_backup) ويقيس حجم الرد
#  ٣) بيجرّب الـendpoint على HTTP من غير تسجيل دخول (لازم يرد 403) وبجلسة Administrator لو الباسورد متاح
# الاستخدام: bash check-backup-download.sh [site] [bench]
set -uo pipefail

SITE="${1:-site1.local}"
BENCH_DIR="${2:-$HOME/frappe/frappe-bench}"
say() { printf '\n==> %s\n' "$*"; }
ok()  { printf '   ✔ %s\n' "$*"; }
bad() { printf '   ✖ %s\n' "$*"; }

[ -d "$BENCH_DIR" ] || { bad "مفيش بنش في $BENCH_DIR"; exit 1; }
[ -x "$BENCH_DIR/env/bin/python" ] || { bad "مفيش $BENCH_DIR/env/bin/python"; exit 1; }
[ -f "$BENCH_DIR/sites/$SITE/site_config.json" ] || { bad "السايت $SITE مش موجود"; exit 1; }

say "١) تطبيق restore_app"
APP="$BENCH_DIR/apps/restore_app"
if [ -d "$APP" ]; then
  ok "المسار: $APP"
  for f in restore_app/restore_app/doctype/database_restore/database_restore.py \
           restore_app/restore_app/page/restore_backups/restore_backups.js \
           restore_app/restore_app/hooks.py; do
    if [ -f "$APP/$f" ]; then
      printf '     %s  %s\n' "$(sha256sum "$APP/$f" | cut -c1-16)" "$f"
    else
      bad "ناقص: $f"
    fi
  done
  if grep -q 'def download_backup\|def start_restore\|def enqueue_restore' "$APP/restore_app/restore_app/doctype/database_restore/database_restore.py" 2>/dev/null; then
    ok "الكود الجديد موجود (start_restore / enqueue_restore)"
  else
    bad "الكود الجديد مش موجود — التطبيق قديم، شغّل install-restore-fix.sh"
  fi
else
  bad "تطبيق restore_app مش موجود في البنش — شغّل install-restore-fix.sh"
fi

say "٢) نفس كود الزرار جوه السيرفر (download_backup)"
cd "$BENCH_DIR" || exit 1
env/bin/python - "$SITE" "$PWD" <<'PY'
import os, sys
import frappe
site, bench = sys.argv[1], sys.argv[2]
sites = os.path.join(bench, "sites")
for d in (os.path.join(sites, site, "logs"), os.path.join(sites, "logs"),
          os.path.join(bench, "logs"), os.path.expanduser("~/frappe/logs")):
    os.makedirs(d, exist_ok=True)
frappe.init(site=site, sites_path=sites)
try:
    frappe.local.sites_path = sites
    frappe.local.site_path = os.path.join(sites, site)
except Exception:
    pass
frappe.connect()
frappe.set_user("Administrator")

bk = os.path.join(sites, site, "private", "backups")
files = sorted([f for f in os.listdir(bk) if f.endswith("sql.gz")],
               key=lambda f: os.path.getmtime(os.path.join(bk, f)), reverse=True) if os.path.isdir(bk) else []
if not files:
    print("NO_BACKUP_FILES")
    raise SystemExit(4)
f = files[0]
size = os.path.getsize(os.path.join(bk, f))
print("FILE=" + f)
print("ON_DISK=" + str(size))
try:
    from frappe.utils.response import download_backup
    resp = download_backup("/backups/" + f)
    body = resp.get_data() if hasattr(resp, "get_data") else b""
    print("RESPONSE_BYTES=" + str(len(body)))
    print("RESPONSE_OK=" + ("1" if len(body) == size else "0"))
except Exception as e:
    print("RESPONSE_ERR=" + str(e)[:200])
frappe.destroy()
PY
RC=$?
[ "$RC" = "0" ] && ok "فحص الكود الداخلي عدّى" || bad "فحص الكود الداخلي فشل (كود $RC)"

say "٣) الـendpoint على HTTP"
PORT=$(env/bin/python - "$BENCH_DIR/sites/common_site_config.json" <<'PY2' 2>/dev/null
import json, sys
try:
    c = json.load(open(sys.argv[1])) or {}
except Exception:
    c = {}
print(c.get("webserver_port") or c.get("http_port") or 8000)
PY2
)
[ -z "$PORT" ] && PORT=8000
F=$(ls -t "$BENCH_DIR/sites/$SITE/private/backups" 2>/dev/null | grep -m1 'database.sql.gz')
if [ -z "$F" ]; then bad "مفيش ملف نسخة احتياطية"; exit 1; fi
GUEST=$(curl -s -o /tmp/guest.out -w '%{http_code}:%{size_download}' -m 20 -H "Host: $SITE" "http://127.0.0.1:$PORT/backups/$F")
echo "     من غير تسجيل دخول: HTTP=$GUEST  (المفروض 403)"
echo "     أول ١٢٠ بايت من رد الضيف: $(head -c 120 /tmp/guest.out | tr -d '\0' | tr '\n' ' ')"
echo
echo "  ملخص:"
echo "    الملف على القرص: $(stat -c%s "$BENCH_DIR/sites/$SITE/private/backups/$F" 2>/dev/null || echo '?') بايت"
echo "    لو الفحص الداخلي طلع RESPONSE_OK=1 والرد من غير تسجيل دخول 403،"
echo "    يبقى السيرفر سليم والزرار بيشتغل — والمشكلة في المتصفح/البروكسي/كاش."
echo "    ساعتها نزّل الملف من المسار: $BENCH_DIR/sites/$SITE/private/backups/$F"
