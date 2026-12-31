#!/usr/bin/env bash
# =============================================================================
# verify-fixes.sh — فحص شامل: كل المشاكل اللي اتصلحت بقت جوه المثبّت فعلاً؟
#
# بيتشغّل بعد التثبيت (على نفس الجهاز) وبيدّي جدول PASS/FAIL لكل بند مع الدليل.
# الاستخدام:  bash customizations/verify-fixes.sh [bench-dir] [site]
#   الافتراضي: ~/frappe/frappe-bench واسم السايت بيتقرا من sites/*/site_config.json
# بيطلع بكود 1 لو فيه أي FAIL. آمن إنك تشغّله كذا مرة (قراءة فقط، ماعدا صنف اختبار
# بيتعمل ويتشال في نفس اللحظة، ونسخة احتياطية لو مفيش ولا نسخة).
# =============================================================================
set -uo pipefail

BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-}"

ok()   { printf '   \u2714 %s\n' "$*"; }
say()  { printf '\n==> %s\n' "$*"; }

PASS=0; FAIL=0; SKIP=0
declare -a ROWS=()

chk() { # chk <id> <description> <evidence> <0|1>
  local id="$1" desc="$2" ev="$3" res="$4"
  if [ "$res" = "1" ]; then
    PASS=$((PASS+1)); printf 'PASS | %-22s | %s | %s\n' "$id" "$desc" "$ev"; ROWS+=("PASS|$id|$desc|$ev")
  elif [ "$res" = "2" ]; then
    SKIP=$((SKIP+1)); printf 'SKIP | %-22s | %s | %s\n' "$id" "$desc" "$ev"; ROWS+=("SKIP|$id|$desc|$ev")
  else
    FAIL=$((FAIL+1)); printf 'FAIL | %-22s | %s | %s\n' "$id" "$desc" "$ev"; ROWS+=("FAIL|$id|$desc|$ev")
  fi
}

# ---------------------------------------------------------------- البيئة
if [ ! -d "$BENCH_DIR/apps" ]; then
  for c in "$HOME/frappe-bench" /frappe/frappe-bench /home/*/frappe/frappe-bench; do
    [ -d "$c/apps" ] && { BENCH_DIR="$c"; break; }
  done
fi
[ -d "$BENCH_DIR/apps" ] || { echo "مفيش bench في $BENCH_DIR"; exit 2; }
cd "$BENCH_DIR" || exit 2

# اسم السايت: من site_config.json — مش من ls (flow-server وapps.json بيسبقوا بالترتيب)
if [ -z "$SITE" ]; then
  for f in sites/*/site_config.json; do
    [ -f "$f" ] || continue
    SITE="$(basename "$(dirname "$f")")"
    break
  done
fi
[ -n "$SITE" ] || { echo "مفيش سايت في $BENCH_DIR/sites"; exit 2; }

BENCH_BIN="$(command -v bench 2>/dev/null || true)"
[ -n "$BENCH_BIN" ] || BENCH_BIN="$HOME/.local/bin/bench"
[ -x "$BENCH_BIN" ] || BENCH_BIN="$BENCH_DIR/env/bin/bench"

export PATH="$HOME/.local/bin:$PATH"
BENCH="$BENCH_BIN"
PW_FILE="$HOME/erpnext-passwords.txt"
ADMINPASS="$(grep -m1 '^ADMINPASS=' "$PW_FILE" 2>/dev/null | cut -d= -f2- || true)"
DBPASS="$(grep -m1 '^DBPASS=' "$PW_FILE" 2>/dev/null | cut -d= -f2- || true)"
BASE="http://127.0.0.1:8000"
CJ="$(mktemp)"

printf 'BENCH=%s\nSITE=%s\nBENCH_BIN=%s\nADMINPASS_LEN=%s\n' "$BENCH_DIR" "$SITE" "$BENCH" "${#ADMINPASS}"

# ---------------------------------------------------------------- 1) Property Setter على item_code
say "1) Property Setter على item_code (كان بيمنع حفظ الصنف)"
PSV="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT value FROM \`tabProperty Setter\` WHERE doc_type='Item' AND field_name='item_code' AND property='reqd' ORDER BY modified DESC LIMIT 1;" 2>/dev/null | tr -d '[:space:]')"
[ -z "$PSV" ] && PSV="(none)"
[ "$PSV" = "0" ] && chk "ps_item_code" "كود الصنف مش إلزامي (Property Setter=0)" "value=$PSV" 1 || chk "ps_item_code" "كود الصنف مش إلزامي (Property Setter=0)" "value=$PSV" 0

# ---------------------------------------------------------------- 2) عمود التكويد الهرمي
COL="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='tabItem Group' AND column_name='custom_item_group_code';" 2>/dev/null | tr -d '[:space:]')"
[ "$COL" = "1" ] && chk "item_group_code_col" "عمود custom_item_group_code موجود في Item Group" "columns=$COL" 1 || chk "item_group_code_col" "عمود custom_item_group_code موجود في Item Group" "columns=${COL:-0}" 0

# ---------------------------------------------------------------- 3) سكربتات التكويد
SS="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT COUNT(*) FROM \`tabServer Script\` WHERE name='Item Code Auto Hierarchical';" 2>/dev/null | tr -d '[:space:]')"
CS="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT COUNT(*) FROM \`tabClient Script\` WHERE name='Item Code Auto From Group';" 2>/dev/null | tr -d '[:space:]')"
[ "${SS:-0}" -ge 1 ] && [ "${CS:-0}" -ge 1 ] && chk "item_code_scripts" "Server Script + Client Script للتكويد موجودين" "server=$SS client=$CS" 1 || chk "item_code_scripts" "Server Script + Client Script للتكويد موجودين" "server=${SS:-0} client=${CS:-0}" 0

# ---------------------------------------------------------------- 4) حفظ صنف فعليًا (API)
say "4) حفظ صنف فعليًا عبر الـAPI"
LOGIN="$(curl -s -c "$CJ" -H "Host: $SITE" -H 'Content-Type: application/json' -d "{\"usr\":\"Administrator\",\"pwd\":\"$ADMINPASS\"}" "$BASE/api/method/login" -o /tmp/vf_login.json -w '%{http_code}' 2>/dev/null)"
if [ "$LOGIN" != "200" ]; then
  chk "item_save" "صنف جديد بيتحفظ من غير خطأ" "login=$LOGIN" 0
else
  GRP="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT name FROM \`tabItem Group\` WHERE is_group=0 ORDER BY name LIMIT 1;" 2>/dev/null | tr -d '[:space:]')"
  [ -n "$GRP" ] || GRP="Products"
  NEWNAME="صنف فحص $(date +%H%M%S)"
  SAVE="$(curl -s -b "$CJ" -H "Host: $SITE" -H 'Content-Type: application/json' -X POST "$BASE/api/resource/Item" -d "{\"item_name\":\"$NEWNAME\",\"item_group\":\"$GRP\",\"stock_uom\":\"Nos\",\"is_stock_item\":0}" -o /tmp/vf_item.json -w '%{http_code}' 2>/dev/null)"
  ITEMNAME="$(python3 -c "import json;print(json.load(open('/tmp/vf_item.json')).get('data',{}).get('name',''))" 2>/dev/null)"
  if [ "$SAVE" = "200" ] && [ -n "$ITEMNAME" ]; then
    curl -s -b "$CJ" -H "Host: $SITE" -X DELETE "$BASE/api/resource/Item/$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$ITEMNAME")" -o /dev/null 2>/dev/null
    chk "item_save" "صنف جديد بيتحفظ من غير خطأ" "http=$SAVE item=$ITEMNAME" 1
  else
    chk "item_save" "صنف جديد بيتحفظ من غير خطأ" "http=$SAVE err=$(head -c 160 /tmp/vf_item.json | tr -d '\n')" 0
  fi
fi

# ---------------------------------------------------------------- 5) نسخة احتياطية: الملف + التنزيل
say "5) النسخة الاحتياطية (مش 109 بايت + مفيش Content-Encoding)"
CEG="$(grep -c 'BACKUP_CE_FIX' apps/frappe/frappe/utils/response.py 2>/dev/null || true)"
[ "${CEG:-0}" -ge 1 ] && chk "backup_ce_patch" "send_private_file بيشيل Content-Encoding" "BACKUP_CE_FIX=$CEG" 1 || chk "backup_ce_patch" "send_private_file بيشيل Content-Encoding" "BACKUP_CE_FIX=0" 0

BK="$(ls -t "sites/$SITE/private/backups"/*database.sql.gz 2>/dev/null | head -1)"
if [ -z "$BK" ]; then
  "$BENCH" --site "$SITE" backup >/tmp/vf_backup.log 2>&1 || true
  BK="$(ls -t "sites/$SITE/private/backups"/*database.sql.gz 2>/dev/null | head -1)"
fi
if [ -n "$BK" ]; then
  BF="$(basename "$BK")"; DSK="$(stat -c%s "$BK" 2>/dev/null || true)"
  DL="$(curl -s -b "$CJ" -H "Host: $SITE" -o /tmp/vf_dl.bin -w '%{size_download}' -m 90 "$BASE/backups/$BF" 2>/dev/null)"
  CEH="$(curl -s -I -b "$CJ" -H "Host: $SITE" "$BASE/backups/$BF" 2>/dev/null | grep -i '^content-encoding:' | tr -d '\r')"
  if [ "${DL:-0}" -gt 1000 ] && [ "${DL:-0}" -eq "${DSK:-0}" ] && [ -z "$CEH" ]; then
    chk "backup_download" "النسخة بتنزل كاملة زي اللي على القرص" "disk=$DSK downloaded=$DL ce=none" 1
  else
    chk "backup_download" "النسخة بتنزل كاملة زي اللي على القرص" "disk=$DSK downloaded=$DL ce=${CEH:-none}" 0
  fi
else
  chk "backup_download" "النسخة بتنزل كاملة زي اللي على القرص" "مفيش ملف نسخة احتياطية" 0
fi

# ---------------------------------------------------------------- 6) قاعدة /flow/<path:app_path>
say "6) قاعدة /flow/<path:app_path> (404 صفحات Flow الداخلية)"
HOOKLINE="$(grep -c '/flow/<path:app_path>' apps/frappe/frappe/hooks.py 2>/dev/null || true)"
FLOW80="$(curl -s -o /dev/null -w '%{http_code}' -b "$CJ" -H "Host: $SITE" -m 15 "$BASE/flow/s/verify-check" 2>/dev/null || echo 000)"
[ "${HOOKLINE:-0}" -ge 1 ] && [ "$FLOW80" != "404" ] && chk "flow_route" "صفحات Flow الداخلية مش 404" "hook=$HOOKLINE /flow/s/verify-check=$FLOW80" 1 || chk "flow_route" "صفحات Flow الداخلية مش 404" "hook=${HOOKLINE:-0} http=$FLOW80" 0

# ---------------------------------------------------------------- 7) زر الاسترجاع مش مكرر
say "7) زر «ابدأ الاسترجاع» مرة واحدة"
RJS="apps/restore_app/restore_app/restore_app/doctype/database_restore/database_restore.js"
if [ -f "$RJS" ]; then
  DUP="$(sed 's://.*::' "$RJS" | grep -c "add_custom_button(.*ابدأ الاسترجاع" 2>/dev/null || true)"
  PRIM="$(sed 's://.*::' "$RJS" | grep -c "set_primary_action(.*ابدأ الاسترجاع" 2>/dev/null || true)"
  [ "${DUP:-0}" = "0" ] && [ "${PRIM:-0}" -ge 1 ] && chk "restore_button" "الزرار الأساسي مرة واحدة بس" "primary=$PRIM custom=$DUP" 1 || chk "restore_button" "الزرار الأساسي مرة واحدة بس" "primary=$PRIM custom=$DUP" 0
else
  chk "restore_button" "الزرار الأساسي مرة واحدة بس" "مفيش $RJS" 0
fi

# ---------------------------------------------------------------- 8) أمان الاسترجاع + الصيانة + إعادة التشغيل
say "8) أمان الاسترجاع: نسخة أمان + وضع صيانة + إعادة تشغيل تلقائية"
RPY="apps/restore_app/restore_app/restore_app/doctype/database_restore/database_restore.py"
if [ -f "$RPY" ]; then
  MM="$(grep -c 'maintenance_mode' "$RPY" 2>/dev/null || true)"
  RS="$(grep -c '_restart_after_restore' "$RPY" 2>/dev/null || true)"
  SF="$(grep -c 'safety' "$RPY" 2>/dev/null || true)"
  [ "${MM:-0}" -ge 1 ] && [ "${RS:-0}" -ge 1 ] && [ "${SF:-0}" -ge 1 ] && chk "restore_safety" "صيانة + إعادة تشغيل + نسخة أمان في الكود" "maintenance=$MM restart=$RS safety=$SF" 1 || chk "restore_safety" "صيانة + إعادة تشغيل + نسخة أمان في الكود" "maintenance=${MM:-0} restart=${RS:-0} safety=${SF:-0}" 0
else
  chk "restore_safety" "صيانة + إعادة تشغيل + نسخة أمان في الكود" "مفيش $RPY" 0
fi

# ---------------------------------------------------------------- 9) العربي + الثيم + السايدبار
say "9) العربي + الثيم + السايدبار"
LANG_DB="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT value FROM tabSingles WHERE doctype='System Settings' AND field='language' LIMIT 1;" 2>/dev/null | tr -d '[:space:]')"
ULANG="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT language FROM tabUser WHERE name='Administrator';" 2>/dev/null | tr -d '[:space:]')"
PT="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT COUNT(*) FROM \`tabInstalled Application\` WHERE app_name='plex_theme';" 2>/dev/null | tr -d '[:space:]')"
SB="$(grep -c 'sidebar_smooth' apps/frappe/frappe/hooks.py 2>/dev/null || true)"
ARUI=0; [ -f apps/plex_theme/plex_theme/ui_strings_ar.json ] && ARUI=1
[ "$ULANG" = "ar" ] && [ "${PT:-0}" -ge 1 ] && [ "${SB:-0}" -ge 1 ] && [ "$ARUI" = "1" ] && chk "arabic_theme" "لغة المستخدم عربي + plex_theme + نصوص عربية + سايدبار" "user=$ULANG sys=${LANG_DB:-default} plex=$PT ar_strings=$ARUI sidebar=$SB" 1 || chk "arabic_theme" "لغة المستخدم عربي + plex_theme + نصوص عربية + سايدبار" "user=${ULANG:-?} sys=${LANG_DB:-default} plex=${PT:-0} ar_strings=$ARUI sidebar=${SB:-0}" 0

# ---------------------------------------------------------------- 10) البروكسي 8080 + socket.io
say "10) البروكسي 8080 (ويب + socket.io) وخدمات redis/socketio"
P8080="$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $SITE" -m 10 'http://127.0.0.1:8080/api/method/ping' 2>/dev/null || echo 000)"
SIO="$(curl -s -m 10 'http://127.0.0.1:8080/socket.io/?EIO=4&transport=polling' 2>/dev/null | head -c 40 | tr -d '\n')"
case "$SIO" in 0\{*sid*) SIOOK=1 ;; *) SIOOK=0 ;; esac
[ "$P8080" = "200" ] && [ "$SIOOK" = "1" ] && chk "proxy_8080" "8080 بيخدم الويب و socket.io" "ping=$P8080 socketio=${SIO:0:20}" 1 || chk "proxy_8080" "8080 بيخدم الويب و socket.io" "ping=$P8080 socketio=${SIO:0:20}" 0

SVCS=""
SVCBAD=""
for u in erpnext erpnext-socketio erpnext-worker erpnext-scheduler erpnext-flow-server; do
  s="$(systemctl is-active "$u" 2>/dev/null || true)"
  SVCS="$SVCS $u=$s"
  [ "$s" = "active" ] || SVCBAD="$SVCBAD $u"
done
[ -z "$SVCBAD" ] && chk "services" "الخدمات الخمسة شغالة" "$SVCS" 1 || chk "services" "الخدمات الخمسة شغالة" "not active:$SVCBAD" 0

# ---------------------------------------------------------------- 11) ملف الباسوردات
say "11) ملف الباسوردات"
if [ -f "$PW_FILE" ]; then
  MODE="$(stat -c '%a' "$PW_FILE" 2>/dev/null)"
  [ -n "$ADMINPASS" ] && [ -n "$DBPASS" ] && [ "$MODE" = "600" ] && chk "passwords_file" "ملف الباسوردات موجود ومحمي" "mode=$MODE admin_len=${#ADMINPASS} db_len=${#DBPASS}" 1 || chk "passwords_file" "ملف الباسوردات موجود ومحمي" "mode=${MODE:-?} admin_len=${#ADMINPASS} db_len=${#DBPASS}" 0
else
  chk "passwords_file" "ملف الباسوردات موجود ومحمي" "مفيش $PW_FILE" 0
fi

# ---------------------------------------------------------------- 12) الشركة والعملة والتوقيت
say "12) الشركة + العملة + التوقيت"
COMP="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT CONCAT(name,'|',default_currency,'|',country) FROM tabCompany LIMIT 1;" 2>/dev/null | tr -d '[:space:]')"
TZDB="$("$BENCH" --site "$SITE" mariadb -N -B -e "SELECT time_zone FROM \`tabSystem Settings\` LIMIT 1;" 2>/dev/null | tr -d '[:space:]')"
case "$COMP" in *"|EGP|"*) COOK=1 ;; *) COOK=0 ;; esac
if [ -z "$COMP" ]; then
  chk "company_currency" "شركة بعملة EGP" "مفيش شركة — السايت لسه ما اتعملهوش إعداد أول (طبيعي على تثبيت نضيف)" 2
elif [ "$COOK" = "1" ]; then
  chk "company_currency" "شركة بعملة EGP" "$COMP tz=${TZDB:-default}" 1
else
  chk "company_currency" "شركة بعملة EGP" "$COMP tz=${TZDB:-default}" 0
fi

# ---------------------------------------------------------------- 13) التطبيقات
say "13) التطبيقات المثبتة"
APPS="$("$BENCH" --site "$SITE" list-apps 2>/dev/null | tr '\n' ' ')"
MISSING=""
for a in erpnext frappe hrms plex_theme restore_app eo_theme eo_bridge accounting_extras shipping_custody eta_compliance; do
  echo "$APPS" | grep -qw "$a" || MISSING="$MISSING $a"
done
[ -z "$MISSING" ] && chk "apps" "كل التطبيقات مثبتة (10)" "apps=$(echo $APPS | wc -w)" 1 || chk "apps" "كل التطبيقات مثبتة (10)" "missing:$MISSING" 0

# ---------------------------------------------------------------- 13ب) المثبّت: الفرع + تطابق الـpayload
say "13ب) المثبّت: فرع التطبيقات + تطابق الـpayload مع customizations/"
INST_SH=""
for c in "${INSTALLER_SH:-}" "${GITHUB_WORKSPACE:-}/install-bench-ubuntu.sh" "./install-bench-ubuntu.sh" "$HOME/install-bench-ubuntu.sh"; do
  [ -n "$c" ] && [ -f "$c" ] && { INST_SH="$c"; break; }
done
if [ -n "$INST_SH" ]; then
  RB="$(grep -m1 'REPO_BRANCH="\${REPO_BRANCH:-' "$INST_SH" 2>/dev/null | sed 's/.*:-\([^}]*\)}.*/\1/')"
  case "$RB" in main|item-codes-v1) RBOK=1 ;; *) RBOK=0 ;; esac
  [ "$RBOK" = "1" ] && chk "apps_branch" "التطبيقات بتتنزّل من نفس فرع المثبّت" "REPO_BRANCH=$RB" 1 || chk "apps_branch" "التطبيقات بتتنزّل من نفس فرع المثبّت" "REPO_BRANCH=${RB:-?}" 0
  WS="${GITHUB_WORKSPACE:-}"
  if [ -n "$WS" ] && [ -d "$WS/customizations" ]; then
    DRIFT="$(python3 - "$INST_SH" "$WS" <<'PYD' 2>/dev/null || echo "ERR"
import gzip, hashlib, io, os, re, sys, tarfile
inst, ws = sys.argv[1], sys.argv[2]
s = open(inst, encoding="utf-8").read()
exp = re.search(r"expected_sha='([0-9a-f]{64})'", s).group(1)
os.chdir(ws)
root = "customizations"
files = []
for dp, dn, fn in os.walk(root):
    dn.sort()
    for f in sorted(fn):
        files.append(os.path.join(dp, f))
files.sort()
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tar:
    for p in files:
        ti = tarfile.TarInfo(p)
        st = os.stat(p)
        ti.size = st.st_size; ti.mtime = 0; ti.mode = 0o644
        ti.uid = ti.gid = 0; ti.uname = ti.gname = "root"
        with open(p, "rb") as fh:
            tar.addfile(ti, fh)
sha = hashlib.sha256(gzip.compress(buf.getvalue(), mtime=0)).hexdigest()
print(("MATCH" if sha == exp else "DRIFT") + f" tree={sha[:12]} embedded={exp[:12]} files={len(files)}")
PYD
)"
    case "$DRIFT" in
      MATCH*) chk "payload_in_sync" "الـpayload المضمّن = شجرة customizations/" "$DRIFT" 1 ;;
      *)      chk "payload_in_sync" "الـpayload المضمّن = شجرة customizations/" "$DRIFT" 0 ;;
    esac
  else
    chk "payload_in_sync" "الـpayload المضمّن = شجرة customizations/" "مفيش شجرة customizations جانب المثبّت" 2
  fi
else
  chk "apps_branch" "التطبيقات بتتنزّل من نفس فرع المثبّت" "ملف المثبّت مش موجود جانب الفحص" 2
  chk "payload_in_sync" "الـpayload المضمّن = شجرة customizations/" "ملف المثبّت مش موجود جانب الفحص" 2
fi

# ---------------------------------------------------------------- 14) idempotency
say "14) إعادة تشغيل سكربت التخصيصات (idempotent)"
CUST_SH="$(dirname "$(readlink -f "$0")")/install_customizations.sh"
if [ -f "$CUST_SH" ]; then
  if bash "$CUST_SH" "$SITE" "$BENCH_DIR" >/tmp/vf_rerun.log 2>&1; then
    chk "idempotent" "تشغيل تاني للتخصيصات بينجح" "rerun=0 log=/tmp/vf_rerun.log" 1
  else
    chk "idempotent" "تشغيل تاني للتخصيصات بينجح" "rerun=$(tail -3 /tmp/vf_rerun.log | tr '\n' ' ')" 0
  fi
else
  chk "idempotent" "تشغيل تاني للتخصيصات بينجح" "مفيش $CUST_SH" 2
fi

# ---------------------------------------------------------------- الملخص
rm -f "$CJ"
say "الملخص"
printf 'PASS=%d  FAIL=%d  SKIP=%d\n' "$PASS" "$FAIL" "$SKIP"
echo
printf '%-4s | %-22s | %s\n' "RES" "ID" "CHECK"
for r in "${ROWS[@]}"; do
  IFS='|' read -r st id desc ev <<<"$r"
  printf '%-4s | %-22s | %s\n' "$st" "$id" "$desc"
done
echo
echo "VERIFY_SUMMARY pass=$PASS fail=$FAIL skip=$SKIP"
[ "$FAIL" -eq 0 ] && echo "VERIFY_RESULT=PASS" || echo "VERIFY_RESULT=FAIL"
[ "$FAIL" -eq 0 ] || exit 1
