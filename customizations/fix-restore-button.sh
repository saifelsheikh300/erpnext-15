#!/usr/bin/env bash
# إصلاح شاشة الاسترجاع: زرار «ابدأ الاسترجاع» كان بيطلع مرتين.
# السبب: الفورم بيرسم الزرار الأساسي (primary action)، والتطبيق كان بيضيف
# كمان زرار تاني بنفس الاسم بـadd_custom_button — فبقوا زرارين جنب بعض.
# السكربت ده بيجيب ملف الفورم المصلّح من الريبو، يحطّه مكانه، ويعيد البناء
# والكاش والخدمة. الوظيفة نفسها ما اتلمستش: نفس الدالة start_restore_ui.
#
# الاستخدام:  bash fix-restore-button.sh [site] [bench-dir]
# مثال:       bash fix-restore-button.sh
#             bash fix-restore-button.sh site1.local ~/frappe/frappe-bench
set -uo pipefail

SITE="${1:-site1.local}"
BENCH_DIR="${2:-$HOME/frappe/frappe-bench}"
PIN="${RB_PIN:-item-codes-v1}"
REL="restore-app/restore_app/restore_app/doctype/database_restore/database_restore.js"
URL="https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/${PIN}/${REL}"
APP="$BENCH_DIR/apps/restore_app"
JS="$APP/restore_app/restore_app/doctype/database_restore/database_restore.js"
STAMP=$(date +%Y%m%d_%H%M%S)

say()  { printf '\n==> %s\n' "$*"; }
ok()   { printf '   \u2714 %s\n' "$*"; }
warn() { printf '   \u26a0 %s\n' "$*"; }
die()  { printf '   \u2716 %s\n' "$*"; exit 1; }

say "١) فحص البيئة"
[ -d "$BENCH_DIR" ] || die "مفيش بنش في $BENCH_DIR — مرّر المسار: bash fix-restore-button.sh $SITE /path/to/frappe-bench"
[ -f "$BENCH_DIR/sites/$SITE/site_config.json" ] || die "السايت $SITE مش موجود في $BENCH_DIR/sites"
[ -d "$APP" ] || die "تطبيق restore_app مش موجود في $APP — ركّبه الأول (install-restore-fix.sh)"
BENCH_BIN="$(command -v bench 2>/dev/null || true)"
if [ -z "$BENCH_BIN" ] && [ -x "$HOME/.local/bin/bench" ]; then BENCH_BIN="$HOME/.local/bin/bench"; fi
if [ -z "$BENCH_BIN" ] && [ -x "$BENCH_DIR/env/bin/bench" ]; then BENCH_BIN="$BENCH_DIR/env/bin/bench"; fi
[ -n "$BENCH_BIN" ] || die "مش لاقي أمر bench — افتح تيرمنال المستخدم اللي شغّال عليه bench"
ok "البيئة تمام"

say "٢) تنزيل ملف الفورم المصلّح من الريبو (فرع $PIN)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL --max-time 120 "$URL" -o "$TMP/database_restore.js" || die "التنزيل فشل — اتأكد من الإنترنت"
grep -q 'set_primary_action' "$TMP/database_restore.js" || die "الملف اللي نزل مش النسخة الصح (مفيش set_primary_action)"
if grep -q 'add_custom_button(__("ابدأ الاسترجاع")' "$TMP/database_restore.js"; then
  die "الملف اللي نزل لسه فيه الزرار الزيادة — الفرع $PIN مش متحدّث"
fi
ok "الملف نزل سليم ($(wc -c < "$TMP/database_restore.js") بايت)"

say "٣) تركيب الملف (القديم محفوظ)"
[ -f "$JS" ] || die "مفيش ملف فورم في $JS — التطبيق شكله مختلف، مش هلمس حاجة"
cp -a "$JS" "$JS.bak_$STAMP" || die "مقدرتش أحفظ النسخة القديمة"
ok "القديم محفوظ: $JS.bak_$STAMP"
cp "$TMP/database_restore.js" "$JS" || die "النسخ فشل — رجّع القديم من $JS.bak_$STAMP"
ok "الملف الجديد في مكانه"

say "٤) build + clear-cache + restart"
cd "$BENCH_DIR" || die "مش لاقي البنش"
if "$BENCH_BIN" build --app restore_app >/tmp/fix-restore-button-build.log 2>&1; then
  ok "build خلص"
else
  tail -15 /tmp/fix-restore-button-build.log
  warn "build رجّع خطأ (مش بيوقف) — لو الشاشة ما اتغيرتش، ابعت اللوج ده"
fi
"$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 && ok "الكاش اتصفّر" || warn "clear-cache رجّع تحذير"
if "$BENCH_BIN" restart >/dev/null 2>&1; then
  ok "الخدمة اتعادت (bench restart)"
elif sudo -n systemctl restart erpnext >/dev/null 2>&1; then
  ok "الخدمة اتعادت (systemctl)"
else
  warn "مقدرتش أعيد التشغيل لوحدي — نفّذ: sudo systemctl restart erpnext"
fi

say "٥) التحقق من الملف اللي على القرص"
grep -q 'set_primary_action' "$JS" || die "الزرار الأساسي مش موجود — رجّع القديم من $JS.bak_$STAMP فورًا"
ok "الزرار الأساسي موجود (الاسترجاع شغال زي ما هو)"
if grep -q 'add_custom_button(__("ابدأ الاسترجاع")' "$JS"; then
  die "لسه فيه الزرار الزيادة — رجّع القديم من $JS.bak_$STAMP"
fi
ok "مفيش زرار زيادة في الكود"

printf '\nخلاص. افتح شاشة الاسترجاع (Tools \u2190 البيانات \u2190 استيراد النسخة الاحتياطية) واضغط Ctrl+Shift+R.\n'
printf 'المفروض تلاقي زرار واحد بس: «ابدأ الاسترجاع».\n'
printf 'ولو لسه زرارين: اضغط Ctrl+Shift+R تاني، ولو فضلت ابعت صورة الشاشة.\n'
