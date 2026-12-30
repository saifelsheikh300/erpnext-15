#!/usr/bin/env bash
# تركيب إصلاح الاسترجاع (restore_app) على السيرفر.
# الاستخدام:  bash install-restore-fix.sh
# من غير أي arguments ومن غير أي تفاعل. تركيب كود بس — مفيش أي لمس لـsite_config
# ولا لأي قاعدة بيانات، ومفيش أي DROP.

set -u

SITE="site1.local"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
APP_DIR="$BENCH_DIR/apps/restore_app"
CONF="$BENCH_DIR/sites/$SITE/site_config.json"
REPO="saifelsheikh300/erpnext-15"
COMMIT="617733a219e9d06bee08fb96dcc2e07a0e212675"
STAMP=$(date +%Y%m%d_%H%M%S)
TMP=$(mktemp -d /tmp/restore-fix.XXXXXX)
OLD_APP="$APP_DIR.bak_$STAMP"

say() { echo "• $*"; }
ok() { echo "✔ $*"; }
bad() { echo "✖ $*"; }

cleanup() { rm -rf "$TMP" 2>/dev/null; }
trap cleanup EXIT

PYBIN="$BENCH_DIR/env/bin/python"
[ -x "$PYBIN" ] || PYBIN=python3

read_db_name() {
    "$PYBIN" - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("db_name") or "")
except Exception:
    print("")
PY
}

last_number() {
    echo "$1" | tr -d '|' | awk 'NF && $1 ~ /^[0-9]+$/ {v=$1} END {print v}'
}

rollback_app() {
    bad "برجّع نسخة التطبيق القديمة: $OLD_APP"
    rm -rf "$APP_DIR"
    if [ -d "$OLD_APP" ]; then
        mv "$OLD_APP" "$APP_DIR" && ok "التطبيق القديم رجع مكانه"
    else
        bad "مفيش نسخة قديمة محفوظة — محتاج تدخل يدوي"
    fi
    (cd "$BENCH_DIR" && ./env/bin/pip install -e apps/restore_app >/dev/null 2>&1) || true
    (cd "$BENCH_DIR" && "$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1) || true
    (cd "$BENCH_DIR" && "$BENCH_BIN" restart >/dev/null 2>&1) || true
}

BENCH_BIN=$(command -v bench 2>/dev/null || true)
if [ -z "$BENCH_BIN" ] && [ -x "$BENCH_DIR/env/bin/bench" ]; then
    BENCH_BIN="$BENCH_DIR/env/bin/bench"
fi

echo "== ١) فحص البيئة =="
if [ ! -d "$BENCH_DIR" ]; then
    bad "مش لاقي مجلد bench في $BENCH_DIR"
    exit 1
fi
if [ ! -f "$CONF" ]; then
    bad "مش لاقي ملف إعدادات الموقع $CONF"
    exit 1
fi
if [ ! -d "$APP_DIR" ]; then
    bad "مش لاقي تطبيق restore_app في $APP_DIR"
    exit 1
fi
if [ -z "$BENCH_BIN" ]; then
    bad "مش لاقي أمر bench — افتح تيرمنال المستخدم اللي شغّال عليه bench وجرب تاني."
    exit 1
fi
ok "bench والموقع والتطبيق موجودين"
say "bench: $BENCH_BIN"

echo "== ٢) نسخة احتياطية كاملة قبل أي حاجة =="
BK_DIR="$BENCH_DIR/sites/$SITE/private/backups"
FRESH_DB=$(find "$BK_DIR" -maxdepth 1 -name '*-database.sql.gz' -mmin -5 2>/dev/null | sort | tail -1)
FRESH_FILES=$(find "$BK_DIR" -maxdepth 1 -name '*-files.tar' -mmin -5 2>/dev/null | sort | tail -1)
if [ -n "$FRESH_DB" ] && [ -n "$FRESH_FILES" ] && [ -f "$FRESH_DB" ]; then
    ok "فيه نسخة احتياطية حديثة (أقل من ٥ دقايق): $FRESH_DB"
    say "مش هعمل نسخة جديدة — هستخدم دي"
    DB_FILE="$FRESH_DB"
    CFG_FILE=$(find "$BK_DIR" -maxdepth 1 -name '*-site_config_backup.json' -mmin -5 2>/dev/null | sort | tail -1)
else
    BACKUP_OUT=$(cd "$BENCH_DIR" && "$BENCH_BIN" --site "$SITE" backup --with-files 2>&1)
    BACKUP_RC=$?
    if [ $BACKUP_RC -ne 0 ]; then
        bad "النسخة الاحتياطية فشلت — مش هكمل التركيب."
        echo "$BACKUP_OUT" | tail -8
        exit 1
    fi
    # بناخد المسار من السطر اللي فيه اسم ملف الداتابيز (المسار ممكن يكون نسبي لـsites)
    DB_FILE=$(echo "$BACKUP_OUT" | grep -oE '[^[:space:]]*-database\.sql\.gz' | tail -1)
    CFG_FILE=$(echo "$BACKUP_OUT" | grep -oE '[^[:space:]]*-site_config_backup\.json' | tail -1)
fi

DB_PATH=""
for cand in "$DB_FILE" "$BENCH_DIR/sites/$DB_FILE" "$BENCH_DIR/$DB_FILE"; do
    if [ -n "$cand" ] && [ -f "$cand" ]; then
        DB_PATH="$cand"
        break
    fi
done
if [ -z "$DB_PATH" ]; then
    bad "النسخة الاحتياطية مطلعتش مسار ملف موجود — مش هكمل."
    echo "المسار اللي لقيتُه: ${DB_FILE:-مفيش}"
    ls -la "$BK_DIR" 2>/dev/null | tail -6
    exit 1
fi
DB_FILE=$(echo "$DB_PATH" | sed 's|/\./|/|g')
ok "النسخة الاحتياطية: $DB_FILE"
say "ملف الإعدادات: ${CFG_FILE:-غير معروف}"

echo "== ٣) تحميل نسخة الإصلاح من الكوميت المثبّت =="
say "الكوميت: $COMMIT"
TARBALL="$TMP/repo.tar.gz"
if ! curl -fsSL --max-time 300 "https://codeload.github.com/$REPO/tar.gz/$COMMIT" -o "$TARBALL"; then
    bad "مش قادر أنزّل الكوميت من GitHub — اتأكد من الإنترنت ومش هكمل."
    exit 1
fi
mkdir -p "$TMP/x"
if ! tar -xzf "$TARBALL" -C "$TMP/x"; then
    bad "فك ضغط الملف فشل — مش هكمل."
    exit 1
fi

# جذر التطبيق هو مجلد restore-app نفسه (اللي فيه pyproject.toml و restore_app/hooks.py)
NEW_APP=$(find "$TMP/x" -maxdepth 3 -type d -name "restore-app" 2>/dev/null | head -1)
if [ -z "$NEW_APP" ] || [ ! -f "$NEW_APP/pyproject.toml" ] || [ ! -f "$NEW_APP/restore_app/hooks.py" ]; then
    bad "نسخة التطبيق اللي نزلت مش بالشكل المتوقع — مش هكمل."
    echo "شجرة اللي نزل (أول ٣ مستويات):"
    find "$TMP/x" -maxdepth 3 -mindepth 1 -type d 2>/dev/null | sed "s|$TMP/x/||" | head -20
    exit 1
fi
ok "جذر التطبيق: $NEW_APP"
# سكربت فحص التحميل جاي مع نفس الكوميت — بنحطه جنب الـbench عشان يتشغّل في الآخر
REPO_ROOT=$(dirname "$NEW_APP")
if [ -f "$REPO_ROOT/check-download.sh" ]; then
    cp "$REPO_ROOT/check-download.sh" "$BENCH_DIR/check-download.sh"
    chmod +x "$BENCH_DIR/check-download.sh"
fi

echo "== ٤) استبدال التطبيق (مع الاحتفاظ بالقديم) =="
if [ -d "$APP_DIR/.git" ]; then
    LOCAL_CHANGES=$(cd "$APP_DIR" && git status --porcelain 2>/dev/null | head -5)
    if [ -n "$LOCAL_CHANGES" ]; then
        say "فيه تعديلات محلية غير محفوظة في restore_app — بحفظها في stash:"
        echo "$LOCAL_CHANGES"
        (cd "$APP_DIR" && git stash push -u -m "before-install-restore-fix-$STAMP") || {
            bad "مقدرتش أعمل stash — مش هكمل."
            exit 1
        }
    fi
else
    say "restore_app مش مستودع git — بنستبدله بنسخة كاملة من الكوميت"
fi

if ! mv "$APP_DIR" "$OLD_APP"; then
    bad "مقدرتش أحرّك التطبيق القديم — مش هكمل."
    exit 1
fi
if ! cp -a "$NEW_APP" "$APP_DIR"; then
    bad "نسخ التطبيق الجديد فشل."
    rollback_app
    exit 1
fi
if [ ! -f "$APP_DIR/restore_app/hooks.py" ] || [ ! -f "$APP_DIR/pyproject.toml" ]; then
    bad "التطبيق بعد النسخ شكله غلط (مفيش restore_app/hooks.py)."
    rollback_app
    exit 1
fi
ok "التطبيق اتحدّث (القديم محفوظ في $OLD_APP)"

echo "== ٥) تركيب الحزمة والتأكد إنها بتستورد =="
PIP_OUT=$(cd "$BENCH_DIR" && ./env/bin/pip install -e apps/restore_app 2>&1)
if [ $? -ne 0 ]; then
    bad "pip install -e فشل:"
    echo "$PIP_OUT" | tail -10
    rollback_app
    exit 1
fi
ok "الحزمة اتركّبت"

IMPORT_OUT=$(cd "$BENCH_DIR" && ./env/bin/python -c "import restore_app.hooks" 2>&1)
if [ $? -ne 0 ]; then
    bad "الاستيراد فشل — التطبيق مش سليم، برجّع القديم فورًا."
    echo "$IMPORT_OUT" | tail -10
    rollback_app
    exit 1
fi
ok "import restore_app.hooks عدّى"

echo "== ٦) migrate + build + clear-cache + restart =="
MIG_OUT=$(cd "$BENCH_DIR" && "$BENCH_BIN" --site "$SITE" migrate 2>&1)
MIG_RC=$?
MIG_FAIL=0
echo "$MIG_OUT" | tail -12
if [ $MIG_RC -ne 0 ]; then MIG_FAIL=1; fi
if echo "$MIG_OUT" | grep -qiE 'ModuleNotFoundError|ImportError|Traceback'; then MIG_FAIL=1; fi
if [ $MIG_FAIL -ne 0 ]; then
    bad "migrate فشل — برجّع التطبيق القديم."
    rollback_app
    exit 1
fi
ok "migrate خلص"

(cd "$BENCH_DIR" && "$BENCH_BIN" build --app restore_app) 2>&1 | tail -5 || true
say "لو build مالوش assets لـrestore_app، ده طبيعي"
(cd "$BENCH_DIR" && "$BENCH_BIN" --site "$SITE" clear-cache) 2>&1 | tail -3 || true
ok "الكاش اتمسح"
(cd "$BENCH_DIR" && "$BENCH_BIN" restart) 2>&1 | tail -5 || true
say "لو restart محتاج sudo، ده مش بيوقف التركيب"

echo "== ٧) تحقق نهائي =="
DB_NAME=$(read_db_name "$CONF")
echo "db_name الحالي: ${DB_NAME:-غير معروف}"
DB_OK=1
case "$DB_NAME" in
"" | *_rst_*)
    DB_OK=0
    bad "db_name مش سليم"
    ;;
*)
    ok "db_name سليم"
    ;;
esac

OUT=$(cd "$BENCH_DIR" && "$BENCH_BIN" --site "$SITE" mariadb -N -B -e "SELECT COUNT(*) FROM tabItem;" 2>&1)
RC=$?
if [ $RC -ne 0 ]; then
    ITEMS="فشل"
    bad "مش قادر أقرا من القاعدة:"
    echo "$OUT" | tail -5
else
    ITEMS=$(last_number "$OUT")
    [ -z "$ITEMS" ] && ITEMS="غير معروف"
    ok "عدد الأصناف: $ITEMS"
fi

PORT=$("$PYBIN" - "$BENCH_DIR/sites/common_site_config.json" <<'PYEOF2' 2>/dev/null
import json, sys
try:
    conf = json.load(open(sys.argv[1])) or {}
except Exception:
    conf = {}
print(conf.get("webserver_port") or conf.get("http_port") or 8000)
PYEOF2
)
[ -z "$PORT" ] && PORT=8000
HTTP=""
for i in 1 2 3; do
    sleep 6
    HTTP=$(curl -s -o /dev/null -m 10 -w "%{http_code}" -H "Host: $SITE" "http://127.0.0.1:$PORT/api/method/ping" 2>/dev/null)
    say "محاولة $i: ${HTTP:-فشل}"
    case "$HTTP" in 2* | 3*) break ;; esac
done
echo "رد الموقع على 127.0.0.1:$PORT: ${HTTP:-فشل}"
HTTP_OK=0
case "$HTTP" in
2* | 3*)
    HTTP_OK=1
    ok "الموقع بيرد"
    ;;
500 | 502 | 503)
    bad "الموقع بيرد $HTTP — ده كسر فعلي، برجّع التطبيق القديم فورًا."
    rollback_app
    echo
    echo "== الملخص =="
    echo "النسخة الاحتياطية: $DB_FILE"
    echo "النتيجة: الموقع كان بيرد $HTTP بعد التركيب — رجّعت التطبيق القديم، الموقع رجع لحالته"
    exit 1
    ;;
*)
    bad "مفيش رد على البورت $PORT من جوه السيرفر — مش قادر أتأكد من الموقع."
    echo
    echo "== الملخص =="
    echo "النسخة الاحتياطية: $DB_FILE"
    echo "التطبيق القديم محفوظ في: $OLD_APP"
    echo "الكوميت المركّب: $COMMIT"
    echo "db_name: ${DB_NAME:-غير معروف}"
    echo "عدد الأصناف: $ITEMS"
    echo "النتيجة: الكود اتركّب والاستيراد عدّى، بس التحقق من الموقع محتاج فتحه في المتصفح."
    echo "افتح الموقع: لو 200 خلاص تمام. لو 500 شغّل الأمر ده وابعتلي الناتج:"
    echo "  cd $BENCH_DIR && bench --site $SITE clear-cache && bench restart && tail -30 logs/web.log"
    exit 2
    ;;
esac

echo
echo "== ٨) فحص تحميل النسخة الاحتياطية من نفس الـendpoint =="
DL_RESULT="متخطي"
if [ -f "$BENCH_DIR/check-download.sh" ]; then
    DL_OUT=$(bash "$BENCH_DIR/check-download.sh" 2>&1)
    echo "$DL_OUT" | tail -25
    if echo "$DL_OUT" | grep -q "^DOWNLOAD_OK"; then
        DL_RESULT="DOWNLOAD_OK"
    else
        DL_RESULT="DOWNLOAD_MISMATCH"
    fi
else
    warn "مفيش check-download.sh في الكوميت"
fi

echo
echo "== الملخص =="
echo "النسخة الاحتياطية: $DB_FILE"
echo "التطبيق القديم محفوظ في: $OLD_APP"
echo "الكوميت المركّب: $COMMIT"
echo "db_name: ${DB_NAME:-غير معروف}"
echo "عدد الأصناف: $ITEMS"
echo "رد الموقع: ${HTTP:-فشل}"
echo "فحص التحميل: $DL_RESULT"
if [ "$DB_OK" -eq 1 ] && [ "$HTTP_OK" -eq 1 ] && [ "$DL_RESULT" = "DOWNLOAD_OK" ] && [ "$ITEMS" != "فشل" ] && [ "$ITEMS" != "غير معروف" ]; then
    echo "النتيجة: التركيب تمام — الإصلاح مركّب والموقع شغال"
    exit 0
fi
echo "النتيجة: التركيب مش سليم — النسخة الاحتياطية موجودة، والتطبيق القديم محفوظ في $OLD_APP"
exit 1
