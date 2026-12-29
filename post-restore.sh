#!/usr/bin/env bash
# post-restore.sh — بعد أي استرجاع نسخة احتياطية، رجّع الواجهة عربي تاني.
#
# الاستخدام:
#   bash post-restore.sh              # على site1.local في ~/frappe/frappe-bench
#   bash post-restore.sh mysite.local # على سايت تاني
#
# السبب: ملف النسخة الاحتياطية جواه System Settings.language=إنجليزي، فالاسترجاع
# بيرجّع الواجهة إنجليزي حتى لو التعريب كان متظبط قبل كده. السكريبت ده بيعيد
# ضبط اللغة (السايت + System Settings + كل المستخدمين) ويصفّر الكاش ويطبع النتيجة.
set -uo pipefail

SITE="${1:-site1.local}"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
cd "$BENCH_DIR" 2>/dev/null || { echo "✖ مش لاقي bench في $BENCH_DIR"; exit 1; }

ok()   { echo " ✔ $*"; }
warn() { echo " ⚠ $*"; }

echo "==> post-restore: الواجهة عربي على $SITE"

# 1) ملفات الترجمة المترجمة (.mo) — من غيرها الشاشات تفضل إنجليزي
if [ ! -f "sites/assets/locale/ar/LC_MESSAGES/frappe.mo" ]; then
  bench compile-po-to-mo --locale ar >/tmp/post-restore-i18n.log 2>&1 \
    && ok "ملفات الترجمة العربية اتبنت" \
    || { warn "compile-po-to-mo فشل (شوف /tmp/post-restore-i18n.log)"; tail -3 /tmp/post-restore-i18n.log; }
fi
_AR_MO=$(find sites/assets/locale -path "*/ar/*" -name "*.mo" 2>/dev/null | wc -l)
ok "ملفات ar.mo: $_AR_MO"

# 2) لغة السايت نفسها
bench --site "$SITE" set-config lang ar >/dev/null 2>&1 \
  && ok "لغة السايت = ar" || warn "مقدرتش أضبط لغة السايت"

# 3) System Settings.language (اللي بيقراه الديسك)
bench --site "$SITE" execute frappe.db.set_single_value --args '["System Settings","language","ar"]' >/dev/null 2>&1 \
  && ok "System Settings.language = ar" || warn "مقدرتش أضبط System Settings.language"

# 4) كل مستخدم لغته فاضية أو إنجليزي تبقى ar
_ar_ok=0
bench --site "$SITE" mariadb -e "set sql_safe_updates=0; update tabUser set language='ar' where ifnull(language,'') in ('','en','en-US','en_US','en-GB')" >/tmp/post-restore-lang.log 2>&1 \
  && _ar_ok=1
if [ "$_ar_ok" = "0" ]; then
  warn "تحديث اللغة دفعة واحدة فشل — بجرب مستخدم واحد واحد"
  tail -3 /tmp/post-restore-lang.log | sed 's/^/  /'
  for _u in $(bench --site "$SITE" mariadb -N -e "select name from tabUser where ifnull(language,'') in ('','en','en-US','en_US','en-GB')" 2>/dev/null); do
    bench --site "$SITE" execute frappe.db.set_value --args "[\"User\", \"$_u\", \"language\", \"ar\"]" >/dev/null 2>&1 && _ar_ok=$((_ar_ok + 1))
  done
fi

# 5) الكاش
bench --site "$SITE" clear-cache >/dev/null 2>&1 && ok "الكاش اتصفّر" || warn "clear-cache رجّع تحذير"

# 6) التحقق بالأرقام
_LANG=$(bench --site "$SITE" execute frappe.db.get_single_value --args '["System Settings","language"]' 2>/dev/null | tail -1)
_USERS=$(bench --site "$SITE" mariadb -N -e "select count(*) from tabUser where language='ar'" 2>/dev/null | tr -d '[:space:]')
echo "POST_RESTORE_LANG=$_LANG"
echo "POST_RESTORE_USERS_AR=$_USERS"
if [ "$_LANG" = "ar" ] && [ -n "$_USERS" ] && [ "$_USERS" != "0" ]; then
  ok "الواجهة عربي — اعمل refresh مرة واحدة في المتصفح (Ctrl+Shift+R)"
else
  warn "لسه مش مضبوط — شوف الأرقام فوق"
  exit 1
fi
