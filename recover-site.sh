#!/usr/bin/env bash
# إنقاذ سايت واقف بعد إعادة تثبيت ناقصة (DoesNotExistError: DocType Website Settings not found).
# بيرجّع أحدث نسخة احتياطية كاملة (داتابيز + files + private-files) ويعيد السايت شغال.
#
# الاستخدام:  bash recover-site.sh [اسم السايت] [مسار البنش]
#            bash recover-site.sh --list      # يعرض النسخ المتاحة وبس، من غير أي تغيير
set -euo pipefail

SITE="${1:-}"
BENCH_DIR="${2:-$HOME/frappe/frappe-bench}"
LIST_ONLY=0
if [ "$SITE" = "--list" ]; then LIST_ONLY=1; SITE="${2:-}"; BENCH_DIR="${3:-$HOME/frappe/frappe-bench}"; fi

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
[ -f "sites/$SITE/site_config.json" ] || { bad "السايت $SITE مش موجود في $BENCH_DIR/sites"; exit 1; }

BK_DIR="sites/$SITE/private/backups"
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
CHK=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e "select (select count(*) from tabDocType), (select count(*) from \`tabWebsite Settings\`), (select count(*) from tabUser)" 2>&1 | tail -1)
echo "  DocTypes | Website Settings | Users = $CHK"
DOCTYPES=$(echo "$CHK" | awk '{print $1}' | tr -dc '0-9')
WS=$(echo "$CHK" | awk '{print $2}' | tr -dc '0-9')
APPS=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | tr '\n' ' ')
echo "  التطبيقات: $APPS"

FAIL=0
[ "${DOCTYPES:-0}" -gt 100 ] || FAIL=1
[ "${WS:-0}" -ge 1 ] || FAIL=1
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
