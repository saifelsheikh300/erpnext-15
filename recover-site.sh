#!/usr/bin/env bash
# إنقاذ سايت واقف بعد إعادة تثبيت ناقصة (DoesNotExistError: DocType Website Settings not found).
# بيرجّع أحدث نسخة احتياطية كاملة (داتابيز + files + private-files) ويعيد السايت شغال.
#
# الاستخدام:  bash recover-site.sh [اسم السايت] [مسار البنش]
#            bash recover-site.sh --list      # يعرض النسخ المتاحة وبس، من غير أي تغيير
set -euo pipefail

SITE=""
BENCH_DIR="$HOME/frappe/frappe-bench"
LIST_ONLY=0
CREATE_SITE=0
FROM_DIR=""
_args=("$@")
_i=0
while [ $_i -lt ${#_args[@]} ]; do
  _a="${_args[$_i]}"
  case "$_a" in
    --list) LIST_ONLY=1 ;;
    --create) CREATE_SITE=1 ;;
    --from) _i=$((_i+1)); FROM_DIR="${_args[$_i]:-}" ;;
    --from=*) FROM_DIR="${_a#--from=}" ;;
    -*) echo "خيار غير معروف: $_a" >&2; exit 1 ;;
    *) if [ -z "$SITE" ]; then SITE="$_a"; else BENCH_DIR="$_a"; fi ;;
  esac
  _i=$((_i+1))
done

say() { printf '\n==> %s\n' "$*"; }
ok()  { printf '  ✔ %s\n' "$*"; }
bad() { printf '  ✖ %s\n' "$*" >&2; }

[ -d "$BENCH_DIR" ] || { bad "مفيش بنش في $BENCH_DIR"; exit 1; }
BENCH_BIN=$(command -v bench 2>/dev/null || true)
[ -z "$BENCH_BIN" ] && [ -x "$BENCH_DIR/env/bin/bench" ] && BENCH_BIN="$BENCH_DIR/env/bin/bench"
[ -n "$BENCH_BIN" ] || { bad "مش لاقي أمر bench"; exit 1; }
cd "$BENCH_DIR"

if [ -z "$SITE" ]; then
  SITE=$(ls sites/*/site_config.json 2>/dev/null | head -1 | xargs -r dirname | xargs -r basename || true)
fi
[ -n "$SITE" ] || { bad "معرفتش اسم السايت — باسبه: bash recover-site.sh <site>"; exit 1; }
if [ ! -f "sites/$SITE/site_config.json" ]; then
  if [ "$CREATE_SITE" = "1" ] || [ "$LIST_ONLY" = "1" ]; then
    :
  else
    bad "السايت $SITE مش موجود في $BENCH_DIR/sites"
    bad "لو السايت اتمسح خالص: bash recover-site.sh $SITE $BENCH_DIR --create --from <مجلد النسخ>"
    exit 1
  fi
fi

if [ -n "$FROM_DIR" ]; then
  BK_DIR="$FROM_DIR"
else
  BK_DIR="sites/$SITE/private/backups"
fi
[ -d "$BK_DIR" ] || { bad "مفيش مجلد نسخ احتياطية: $BK_DIR"; exit 1; }

DB=$(ls -t "$BK_DIR"/*-database.sql.gz 2>/dev/null | head -1 || true)
[ -n "$DB" ] || { bad "مفيش نسخة داتابيز في $BK_DIR"; exit 1; }
STAMP=$(basename "$DB" | sed 's/-database\.sql\.gz$//')
PUB=$(ls -t "$BK_DIR/${STAMP}-files.tar" 2>/dev/null | head -1 || true)
PRIV=$(ls -t "$BK_DIR/${STAMP}-private-files.tar" 2>/dev/null | head -1 || true)

say "السايت: $SITE"
echo "  البنش: $BENCH_DIR"
echo "  النسخة: $DB ($(wc -c < "$DB" | tr -d ' ') بايت)"
[ -n "$PUB" ] && echo "  ملفات: $PUB ($(wc -c < "$PUB" | tr -d ' ') بايت)"
[ -n "$PRIV" ] && echo "  ملفات خاصة: $PRIV ($(wc -c < "$PRIV" | tr -d ' ') بايت)"

if [ "$LIST_ONLY" = "1" ]; then
  say "النسخ المتاحة (الأحدث أولًا)"
  ls -lt "$BK_DIR" | head -12
  exit 0
fi

if [ ! -f "sites/$SITE/site_config.json" ]; then
  say "السايت مش موجود — هعمله من جديد بنفس الاسم قبل الاسترجاع"
  ROOT_PW=$(python3 -c "import json,sys;c=json.load(open(sys.argv[1]));print(c.get('root_password') or c.get('mariadb_root_password') or '')" "sites/common_site_config.json" 2>/dev/null || true)
  ADMIN_TMP=$(python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(18)))')
  if [ -n "$ROOT_PW" ]; then
    "$BENCH_BIN" new-site "$SITE" --db-root-password "$ROOT_PW" --admin-password "$ADMIN_TMP" \
      || "$BENCH_BIN" new-site "$SITE" --db-root-password "$ROOT_PW" --admin-password "$ADMIN_TMP" --no-mariadb-socket
  else
    "$BENCH_BIN" new-site "$SITE" --admin-password "$ADMIN_TMP" \
      || "$BENCH_BIN" new-site "$SITE" --admin-password "$ADMIN_TMP" --no-mariadb-socket
  fi
  ok "اتعمل سايت جديد: $SITE"
fi

say "٠) وقف العمليات اللي بتكتب على السايت"
"$BENCH_BIN" --site "$SITE" set-maintenance-mode on >/dev/null 2>&1 || true
ok "maintenance mode"

say "١) استرجاع النسخة (بالقوة، لأن السايت الحالي مش سليم)"
ARGS=(--site "$SITE" --force restore "$DB")
[ -n "$PUB" ] && ARGS+=(--with-public-files "$PUB")
[ -n "$PRIV" ] && ARGS+=(--with-private-files "$PRIV")
set +e
"$BENCH_BIN" "${ARGS[@]}" 2>&1 | tee /tmp/recover_restore.log | tail -8
RC=${PIPESTATUS[0]}
set -e
if [ "$RC" -ne 0 ]; then
  bad "الاسترجاع فشل (كود $RC) — السايت زي ما هو، شوف /tmp/recover_restore.log"
  "$BENCH_BIN" --site "$SITE" set-maintenance-mode off >/dev/null 2>&1 || true
  exit 1
fi
ok "النسخة رجعت"

say "٢) migrate + clear-cache"
"$BENCH_BIN" --site "$SITE" migrate 2>&1 | tail -5
"$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 || true

say "٣) التحقق إن السايت رجع سليم"
CHK=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e "select (select count(*) from tabDocType), (select count(*) from tabUser), (select count(*) from tabItem)" 2>&1 | tail -1 || true)
echo "  DocTypes | Users | Items = $CHK"
DOCTYPES=$(echo "$CHK" | awk '{print $1}' | tr -dc '0-9')
WS=$(echo "$CHK" | awk '{print $2}' | tr -dc '0-9')
APPS=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | tr '\n' ' ')
echo "  التطبيقات: $APPS"

FAIL=0
[ "${DOCTYPES:-0}" -gt 100 ] || FAIL=1
[ "${WS:-0}" -ge 1 ] || FAIL=1   # عدد المستخدمين (مش Website Settings — الجدول ده مش موجود في كل نسخة)
for a in frappe erpnext plex_theme; do echo "$APPS" | grep -q "$a" || FAIL=1; done
if [ "$FAIL" -ne 0 ]; then
  bad "السايت لسه مش سليم بعد الاسترجاع"
  exit 1
fi

say "٤) إرجاع الشكل والتكويد"
"$BENCH_BIN" --site "$SITE" execute plex_theme.setup.reapply_theme 2>&1 | tail -4 || true
"$BENCH_BIN" --site "$SITE" set-maintenance-mode off >/dev/null 2>&1 || true
ok "maintenance mode off"

say "تم — السايت رجع شغال"
echo "  لو لسه فيه مشكلة: شوف /tmp/recover_restore.log"
