#!/usr/bin/env bash
# fix-site-config.sh — إنقاذ سريع لو الاسترجاع ساب السايت مشاور على قاعدة غلط.
# بيشتغل من غير ما يحتاج السايت شغال (بيتعامل مع الملفات وقاعدة البيانات مباشرة).
#
#   bash fix-site-config.sh --list                 # جرد: القواعد، عدد جداولها، والنسخ الاحتياطية
#   bash fix-site-config.sh --db <db_name>         # خلّي السايت يشاور على القاعدة دي + ظبط الصلاحيات
#   bash fix-site-config.sh --rollback             # رجّع site_config من نسخة .pre-restore
#   bash fix-site-config.sh --cleanup-temp [--yes] # اعرض/اشيل القواعد المؤقتة اللي اسمها بيبدأ بـ_
#
# مش بيطبع أي باسورد، وبياخد نسخة من site_config.json قبل أي تعديل.
set -uo pipefail

BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
SITE="${SITE:-site1.local}"
CONF="$BENCH_DIR/sites/$SITE/site_config.json"
COMMON="$BENCH_DIR/sites/common_site_config.json"

say() { printf '\n==> %s\n' "$*"; }
ok()  { printf '  \u2714 %s\n' "$*"; }
warn(){ printf '  \u26a0 %s\n' "$*"; }
bad() { printf '  \u2716 %s\n' "$*"; }

[ -f "$CONF" ] || { bad "مفيش $CONF — اتأكد من المسار (BENCH_DIR=$BENCH_DIR)"; exit 1; }

ROOT_PW="$(python3 -c "import json,sys;print(json.load(open('$COMMON')).get('root_password',''))" 2>/dev/null)"
DB_PW="$(python3 -c "import json;print(json.load(open('$CONF')).get('db_password',''))" 2>/dev/null)"
CUR_DB="$(python3 -c "import json;print(json.load(open('$CONF')).get('db_name',''))" 2>/dev/null)"
[ -n "$ROOT_PW" ] || { bad "مفيش root_password في $COMMON — مش هقدر أعدّل القواعد."; exit 1; }

mysql_root() { mysql -uroot -p"$ROOT_PW" -N -B -e "$1"; }

do_list() {
  say "site_config.json"
  echo "  db_name = ${CUR_DB:-<فاضي!>}"
  python3 -c "import json;c=json.load(open('$CONF'));print('  encryption_key موجود:', 'نعم' if c.get('encryption_key') else 'لأ')"
  [ -f "$CONF.pre-restore" ] && warn "فيه ملف $CONF.pre-restore — يعني استرجاع اتقطع في النص"

  say "القواعد على السيرفر"
  mysql_root "SELECT table_schema, COUNT(*) AS tables, ROUND(SUM(data_length+index_length)/1024/1024,1) AS mb FROM information_schema.tables WHERE table_schema NOT IN ('information_schema','performance_schema','mysql','sys') GROUP BY 1 ORDER BY 3 DESC;"

  say "النسخ الاحتياطية (الأحدث فوق)"
  ls -1t "$BENCH_DIR/sites/$SITE/private/backups/" 2>/dev/null | head -8 | sed 's/^/    /'
}

do_switch() {
  local db="$1"
  local exists
  exists="$(mysql_root "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$db';")"
  if [ "${exists:-0}" = "0" ]; then
    bad "القاعدة $db مش موجودة."
    exit 1
  fi
  local tables
  tables="$(mysql_root "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db';")"
  say "القاعدة $db فيها $tables جدول"
  if [ "${tables:-0}" = "0" ]; then
    bad "القاعدة فاضية — مش هحوّل السايت عليها. استخدم نسخة احتياطية بدل كده."
    exit 1
  fi
  mysql_root "SELECT table_name, table_rows FROM information_schema.tables WHERE table_schema='$db' AND table_name IN ('tabUser','tabCompany','tabSales Invoice','tabSingles');" | sed 's/^/    /'

  cp "$CONF" "$CONF.before-switch.$(date +%H%M%S)"
  python3 - "$CONF" "$db" <<'PY'
import json, sys
path, db = sys.argv[1], sys.argv[2]
conf = json.load(open(path))
conf["db_name"] = db
json.dump(conf, open(path + ".tmp", "w"), indent=1, sort_keys=True)
import os
os.replace(path + ".tmp", path)
print("  \u2714 site_config.json: db_name = %s" % db)
PY
  mysql_root "CREATE USER IF NOT EXISTS '$db'@'localhost' IDENTIFIED BY '$DB_PW'; ALTER USER '$db'@'localhost' IDENTIFIED BY '$DB_PW'; GRANT ALL PRIVILEGES ON \`$db\`.* TO '$db'@'localhost'; FLUSH PRIVILEGES;"
  ok "صلاحيات المستخدم $db@localhost متظبطة"
  ( cd "$BENCH_DIR" && bench --site "$SITE" clear-cache ) && ok "الكاش اتصفّر"
  say "تحقق نهائي"
  ( cd "$BENCH_DIR" && bench --site "$SITE" execute frappe.db.sql --args '["select count(*) from tabUser"]' ) && ok "السايت بيقرا من القاعدة" || bad "السايت لسه مش قادر يقرا — شوف الخطأ فوق"
}

do_rollback() {
  [ -f "$CONF.pre-restore" ] || { bad "مفيش $CONF.pre-restore — مفيش حاجة أرجعها."; exit 1; }
  cp "$CONF" "$CONF.before-rollback.$(date +%H%M%S)"
  cp "$CONF.pre-restore" "$CONF"
  ok "site_config.json رجع للنسخة اللي قبل الاسترجاع"
  do_list
}

do_cleanup() {
  local yes="${1:-}"
  say "قواعد مؤقتة (اسمها بيبدأ بـ_ ومش القاعدة الحالية)"
  mysql_root "SELECT schema_name FROM information_schema.schemata WHERE schema_name LIKE '\\_%' AND schema_name NOT IN ('information_schema','performance_schema');" > /tmp/_tmp_dbs.txt
  if [ ! -s /tmp/_tmp_dbs.txt ]; then
    ok "مفيش قواعد مؤقتة."
    return 0
  fi
  local found=0
  while read -r db; do
    [ -n "$db" ] || continue
    [ "$db" = "$CUR_DB" ] && { warn "$db هي قاعدة السايت الحالية — مش هتتشال"; continue; }
    local tables
    tables="$(mysql_root "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db';")"
    printf '    %s — %s جدول\n' "$db" "$tables"
    found=$((found+1))
  done < /tmp/_tmp_dbs.txt
  [ "$found" -eq 0 ] && { ok "مفيش حاجة تتشال."; return 0; }

  if [ "$yes" != "--yes" ]; then
    printf '\n  ده اللي هيتشال. للتأكيد: bash fix-site-config.sh --cleanup-temp --yes\n'
    return 0
  fi
  while read -r db; do
    [ -n "$db" ] || continue
    [ "$db" = "$CUR_DB" ] && continue
    mysql_root "DROP DATABASE IF EXISTS \`$db\`;" && ok "القاعدة $db اتشالت"
    mysql_root "DROP USER IF EXISTS '$db'@'localhost';" && ok "المستخدم $db@localhost اتشال"
  done < /tmp/_tmp_dbs.txt
  rm -f /tmp/_tmp_dbs.txt
}

case "${1:-}" in
  --list) do_list ;;
  --db) [ -n "${2:-}" ] || { bad "استخدم: --db <db_name>"; exit 1; }; do_switch "$2" ;;
  --rollback) do_rollback ;;
  --cleanup-temp) do_cleanup "${2:-}" ;;
  *) echo "استخدم: --list | --db <db_name> | --rollback | --cleanup-temp [--yes]"; exit 1 ;;
esac
