#!/usr/bin/env bash
# حذف القواعد المؤقتة اللي سابتها محاولات الاسترجاع القديمة.
# الاستخدام:  bash clean-temp-dbs.sh
#
# آمن بالتصميم:
#   • بيطبع الأول كل اللي هيتحذف، ومش بيحذف غير بعد ما تكتب كلمة delete.
#   • مش بيلمس قاعدة الموقع الحالية (db_name) ولا القاعدة الأصلية site1_local.
#   • لو مش قادر يدخل بـroot، بيطبع الأوامر ويكمّلش لوحده.

set -u

SITE="site1.local"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
CONF="$BENCH_DIR/sites/$SITE/site_config.json"
COMMON="$BENCH_DIR/sites/common_site_config.json"

say() { echo "• $*"; }
ok() { echo "✔ $*"; }
bad() { echo "✖ $*"; }

if [ ! -f "$CONF" ]; then
    bad "مش لاقي $CONF"
    exit 1
fi

CURRENT=$(python3 - "$CONF" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("db_name") or "")
except Exception:
    print("")
PY
)
ORIGINAL=$(echo "$SITE" | tr '.' '_')
say "قاعدة الموقع الحالية: ${CURRENT:-غير معروف}"
say "القاعدة الأصلية المحفوظة: $ORIGINAL"

ROOT_PW=""
if [ -f "$COMMON" ]; then
    ROOT_PW=$(python3 - "$COMMON" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("root_password") or "")
except Exception:
    print("")
PY
)
fi

MYSQL_ARGS=(-uroot)
if [ -n "$ROOT_PW" ]; then
    MYSQL_ARGS+=("-p$ROOT_PW")
fi

echo "== القواعد المؤقتة الموجودة =="
ALL=$(mysql "${MYSQL_ARGS[@]}" -N -B -e \
    "SELECT schema_name FROM information_schema.schemata WHERE INSTR(schema_name,'_rst_') > 0 ORDER BY schema_name;" 2>/dev/null)
if [ $? -ne 0 ]; then
    bad "مش قادر أدخل على MariaDB بـroot — مش هحذف حاجة."
    say "شغّل الأوامر دي بنفسك بعد ما تتأكد:"
    echo "    mysql -uroot -p -e \"SHOW DATABASES LIKE '%\\\\_rst\\\\_%';\""
    exit 1
fi

TO_DROP=()
while IFS= read -r db; do
    [ -z "$db" ] && continue
    if [ "$db" = "$CURRENT" ]; then
        say "بسيب $db (دي قاعدة الموقع الحالية)"
        continue
    fi
    if [ "$db" = "$ORIGINAL" ]; then
        say "بسيب $db (دي القاعدة الأصلية)"
        continue
    fi
    TO_DROP+=("$db")
done <<< "$ALL"

if [ ${#TO_DROP[@]} -eq 0 ]; then
    ok "مفيش قواعد مؤقتة محتاجة حذف"
    exit 0
fi

echo
echo "هيتم حذف القواعد دي نهائيًا:"
for db in "${TO_DROP[@]}"; do
    echo "   - $db"
done
echo
echo "لو متأكد، اكتب كلمة delete وبعدين Enter (أي حاجة تانية = إلغاء):"
read -r ANSWER
if [ "$ANSWER" != "delete" ]; then
    say "اتلغى — مفيش حاجة اتحذفت"
    exit 0
fi

FAILED=0
for db in "${TO_DROP[@]}"; do
    if mysql "${MYSQL_ARGS[@]}" -e "DROP DATABASE IF EXISTS \`$db\`;" 2>/dev/null; then
        ok "اتحذفت: $db"
    else
        bad "فشل حذف: $db"
        FAILED=1
    fi
done

echo
echo "== الملخص =="
LEFT=$(mysql "${MYSQL_ARGS[@]}" -N -B -e \
    "SELECT schema_name FROM information_schema.schemata WHERE INSTR(schema_name,'_rst_') > 0 ORDER BY schema_name;" 2>/dev/null | grep -v -x "$CURRENT" || true)
if [ -z "$LEFT" ]; then
    ok "مفيش قواعد مؤقتة متبقية"
else
    say "لسه موجود:"
    echo "$LEFT" | while read -r db; do [ -n "$db" ] && echo "   - $db"; done
    exit 1
fi
[ "$FAILED" -ne 0 ] && exit 1
exit 0
