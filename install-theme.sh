#!/usr/bin/env bash
# تركيب نسخة plex_theme الجديدة على تثبيت قائم — كود بس، من غير أي لمس للداتا.
# الاستخدام:  bash install-theme.sh        (من غير أي arguments ومن غير أي متغيرات)
#
# اللي بيعمله: نسخة احتياطية من التطبيق القديم → نسخ النسخة الجديدة → pip install -e →
#              التأكد إن الدوال الجديدة بتستورد → ولو أي خطوة فشلت يرجّع القديم فورًا.
# مبينفّذش migrate ومبيلمسش الداتا ولا الأصناف ولا الفئات.

set -u

SITE="${SITE:-site1.local}"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
APP_DIR="$BENCH_DIR/apps/plex_theme"
REPO="saifelsheikh300/erpnext-15"
COMMIT="25a0e35be08873ba83c4485f893ac4b9dea0bca3"
STAMP=$(date +%Y%m%d_%H%M%S)
TMP=$(mktemp -d /tmp/theme-install.XXXXXX)
OLD_APP="$APP_DIR.bak_$STAMP"
trap 'rm -rf "$TMP"' EXIT

say() { echo "• $*"; }
ok()  { echo "✔ $*"; }
bad() { echo "✖ $*"; }

rollback() {
    bad "برجّع نسخة plex_theme القديمة"
    rm -rf "$APP_DIR"
    if [ -d "$OLD_APP" ]; then
        mv "$OLD_APP" "$APP_DIR"
        (cd "$BENCH_DIR" && ./env/bin/pip install -e apps/plex_theme >/dev/null 2>&1) || true
        (cd "$BENCH_DIR" && "$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1) || true
        ok "التطبيق القديم رجع مكانه"
    else
        bad "مفيش نسخة قديمة — محتاج تدخل يدوي"
    fi
}

echo "== ١) فحص البيئة =="
if [ ! -d "$BENCH_DIR/apps" ]; then
    if command -v bench >/dev/null 2>&1; then
        CAND=$(dirname "$(dirname "$(readlink -f "$(command -v bench)")")")
        [ -d "$CAND/apps" ] && BENCH_DIR="$CAND" && APP_DIR="$BENCH_DIR/apps/plex_theme" && OLD_APP="$APP_DIR.bak_$STAMP"
    fi
fi
if [ ! -d "$BENCH_DIR/apps" ]; then
    bad "مش لاقي مجلد bench — شغّل السكربت من تيرمنال المستخدم اللي شغّال عليه bench."
    exit 1
fi
if [ ! -d "$APP_DIR" ]; then
    bad "مفيش تطبيق plex_theme في $APP_DIR — ده سكربت تحديث مش تركيب أول."
    exit 1
fi
BENCH_BIN=$(command -v bench 2>/dev/null || true)
[ -z "$BENCH_BIN" ] && [ -x "$BENCH_DIR/env/bin/bench" ] && BENCH_BIN="$BENCH_DIR/env/bin/bench"
[ -z "$BENCH_BIN" ] && { bad "مش لاقي أمر bench."; exit 1; }
cd "$BENCH_DIR" || exit 1
ok "bench: $BENCH_DIR"
ok "التطبيق: $APP_DIR"

echo
echo "== ٢) نسخة احتياطية من التطبيق الحالي =="
if ! cp -a "$APP_DIR" "$OLD_APP"; then
    bad "النسخة الاحتياطية فشلت — مش هكمل."
    exit 1
fi
ok "النسخة القديمة محفوظة: $OLD_APP"

echo
echo "== ٣) تحميل النسخة الجديدة من الكوميت $COMMIT =="
if ! curl -fsSL --max-time 300 "https://codeload.github.com/$REPO/tar.gz/$COMMIT" -o "$TMP/repo.tar.gz"; then
    bad "مش قادر أنزّل الكوميت — مش هكمل."
    exit 1
fi
mkdir -p "$TMP/x"
tar -xzf "$TMP/repo.tar.gz" -C "$TMP/x" || { bad "فك الضغط فشل"; exit 1; }
# التطبيق ممكن يكون في apps/plex_theme أو customizations/apps/plex_theme
# (الاتنين موجودين في الريبو) — بنختار أول واحد فيه plex_theme/setup.py.
NEW_APP=""
for cand in $(find "$TMP/x" -maxdepth 6 -type d -name plex_theme 2>/dev/null); do
    if [ -f "$cand/plex_theme/setup.py" ] && [ -f "$cand/plex_theme/hooks.py" ]; then
        NEW_APP="$cand"
        break
    fi
done
if [ -z "$NEW_APP" ]; then
    bad "نسخة التطبيق اللي نزلت مش بالشكل المتوقع — مش هكمل."
    find "$TMP/x" -maxdepth 6 -type d -name plex_theme 2>/dev/null | head -8
    exit 1
fi
ok "جذر التطبيق الجديد: $NEW_APP"

echo
echo "== ٤) استبدال ملفات التطبيق (من غير أي لمس للداتا) =="
rm -rf "$APP_DIR"
if ! cp -a "$NEW_APP" "$APP_DIR"; then
    bad "النسخ فشل."
    rollback
    exit 1
fi
if [ ! -f "$APP_DIR/plex_theme/setup.py" ] || [ ! -f "$APP_DIR/plex_theme/hooks.py" ]; then
    bad "التطبيق بعد النسخ شكله غلط."
    rollback
    exit 1
fi
ok "الملفات اتحدّثت"

echo
echo "== ٥) تركيب الحزمة والتأكد من الدوال الجديدة =="
PIP_OUT=$(./env/bin/pip install -e apps/plex_theme 2>&1)
if [ $? -ne 0 ]; then
    bad "pip install -e فشل:"
    echo "$PIP_OUT" | tail -8
    rollback
    exit 1
fi
ok "الحزمة اتركّبت"

CHECK_OUT=$(./env/bin/python -c 'import plex_theme.setup as s; print("ok", callable(s.reapply_theme), callable(s.theme_health), callable(s.after_migrate), callable(s.install_item_codes))' 2>&1)
if [ $? -ne 0 ] || ! echo "$CHECK_OUT" | grep -q 'ok True True True True'; then
    bad "الدوال الجديدة مش بتستورد — برجّع القديم فورًا."
    echo "$CHECK_OUT" | tail -8
    rollback
    exit 1
fi
ok "reapply_theme + theme_health + after_migrate + install_item_codes كلهم موجودين"

"$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 || true
ok "الكاش اتمسح"

echo
echo "== النتيجة: النسخة الجديدة اتركّبت =="
echo "  التطبيق القديم محفوظ في: $OLD_APP"
echo "  الكوميت: $COMMIT"
echo "  اللي اتغير: ملفات الكود بس (دوال + هوك after_migrate)."
echo "  اللي ماتغيّرش: الداتا، الأصناف، الفئات، النسخ الاحتياطية، إعدادات الموقع."
echo "  الخطوة الجاية (اختيارية):"
echo "    bench --site $SITE migrate"
echo "  ده اللي بيشغّل هوك after_migrate اللي بيرجّع الشكل والتكويد لوحدهم."
exit 0
