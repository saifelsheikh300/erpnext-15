#!/usr/bin/env bash
# إصلاح سريع لموقع ERPNext بعد ما شاشة الاسترجاع القديمة تسيب db_name على قاعدة مؤقتة.
# الاستخدام:  bash fix-site.sh
# من غير أي arguments ومن غير أي تفاعل. قراءة + set-config بس، مفيش أي حذف أو DROP.

set -u

SITE="site1.local"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
SITE_DIR="$BENCH_DIR/sites/$SITE"
CONF="$SITE_DIR/site_config.json"
MARKER="$CONF.pre-restore"

say() { echo "• $*"; }
ok() { echo "✔ $*"; }
bad() { echo "✖ $*"; }
PROBLEM=0

read_db_name() {
    python3 - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("db_name") or "")
except Exception:
    print("")
PY
}

# بياخد آخر قيمة رقمية من مخرجات mariadb (سواء فيها header أو لأ)
last_number() {
    echo "$1" | tr -d '|' | awk 'NF && $1 ~ /^[0-9]+$/ {v=$1} END {print v}'
}

echo "== ١) فحص الموقع والإعدادات =="
if [ ! -d "$BENCH_DIR" ]; then
    bad "مش لاقي مجلد bench في $BENCH_DIR"
    exit 1
fi
if [ ! -f "$CONF" ]; then
    bad "مش لاقي ملف الإعدادات $CONF"
    exit 1
fi

DB_NAME=$(read_db_name "$CONF")
if [ -z "$DB_NAME" ]; then
    bad "مفيش db_name في site_config — مش هلمس حاجة"
    exit 1
fi
say "db_name الحالي: $DB_NAME"

case "$DB_NAME" in
*_rst_*)
    say "ده اسم قاعدة مؤقتة (فيه _rst_) — هنرجّع القاعدة الأصلية"
    ORIGINAL=""
    if [ -f "$MARKER" ]; then
        ORIGINAL=$(read_db_name "$MARKER")
        if [ -n "$ORIGINAL" ]; then
            say "لقيت علامة .pre-restore — القاعدة الأصلية: $ORIGINAL"
        fi
    fi
    if [ -z "$ORIGINAL" ]; then
        ORIGINAL=$(echo "$SITE" | tr '.' '_')
        say "مفيش علامة .pre-restore — بحسب اسم القاعدة من اسم الموقع: $ORIGINAL"
    fi
    case "$ORIGINAL" in
    *_rst_*)
        bad "القاعدة الأصلية نفسها فيها _rst_ — مش هكتب حاجة غلط"
        exit 1
        ;;
    esac

    echo "== ٢) إرجاع db_name =="
    python3 - "$CONF" "$ORIGINAL" <<'PY'
import json, os, sys

path, db_name = sys.argv[1], sys.argv[2]
with open(path) as f:
    conf = json.load(f)
conf["db_name"] = db_name
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(conf, f, indent=1, sort_keys=True)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, path)
PY
    if [ $? -ne 0 ]; then
        bad "مقدرتش أكتب site_config — مش هكمل"
        exit 1
    fi
    NEW_NAME=$(read_db_name "$CONF")
    ok "site_config اتكتب: db_name = $NEW_NAME"
    ;;
*)
    ok "الإعداد سليم — db_name مش مؤقت، مش محتاج تغيير"
    ;;
esac

echo "== ٣) التحقق إن القاعدة فيها بيانات =="
OUT=$(cd "$BENCH_DIR" && bench --site "$SITE" mariadb -N -B -e "SELECT COUNT(*) FROM tabItem;" 2>&1)
RC=$?
if [ $RC -ne 0 ]; then
    bad "مش قادر أقرا من القاعدة — دي آخر رسالة:"
    echo "$OUT" | tail -5
    ITEMS="فشل"
    PROBLEM=1
else
    ITEMS=$(last_number "$OUT")
    if [ -z "$ITEMS" ]; then
        bad "قرأت القاعدة بس مقدرتش أطلع العدد — دي المخرجات:"
        echo "$OUT" | tail -8
        ITEMS="غير معروف"
        PROBLEM=1
    else
        ok "عدد الأصناف في القاعدة: $ITEMS"
    fi
fi

echo "== ٤) مسح الكاش =="
if (cd "$BENCH_DIR" && bench --site "$SITE" clear-cache) 2>&1 | tail -3; then
    ok "الكاش اتمسح"
else
    bad "مسح الكاش فشل — كملنا برضه"
fi

echo "== ٥) إعادة تشغيل الخدمات =="
(cd "$BENCH_DIR" && bench restart) 2>&1 | tail -6 || true
say "لو restart محتاج صلاحية sudo، ده مش بيوقف الإصلاح"

echo "== ٦) قواعد مؤقتة موجودة على السيرفر (قراءة فقط — مفيش حذف) =="
TEMPS=$(cd "$BENCH_DIR" && bench --site "$SITE" mariadb -N -B \
    -e "SELECT schema_name FROM information_schema.schemata WHERE INSTR(schema_name,'_rst_') > 0 ORDER BY schema_name;" 2>/dev/null)
if [ -z "$TEMPS" ]; then
    ok "مفيش قواعد مؤقتة متراكمة"
else
    echo "$TEMPS" | while read -r db; do
        [ -n "$db" ] && echo "   - $db"
    done
    say "دي متسابة من محاولات قديمة. للحذف استخدم clean-temp-dbs.sh (بيسأل تأكيد قبل أي حذف)."
fi

echo
echo "== الملخص =="
FINAL=$(read_db_name "$CONF")
echo "db_name الحالي: ${FINAL:-غير معروف}"
echo "عدد الأصناف: $ITEMS"
case "$FINAL" in
*_rst_*)
    echo "النتيجة: لسه فيه _rst_ في db_name — محتاج مراجعة"
    exit 1
    ;;
esac
if [ "$ITEMS" = "فشل" ] || [ "$ITEMS" = "غير معروف" ]; then
    echo "النتيجة: الإعداد اتظبط بس القراءة من القاعدة فشلت — ابعت الرسالة اللي فوق"
    exit 1
fi
if [ "$PROBLEM" -ne 0 ]; then
    echo "النتيجة: فيه خطوة محتاجة مراجعة"
    exit 1
fi
echo "النتيجة: تمام — db_name سليم والقاعدة فيها بيانات"
exit 0
