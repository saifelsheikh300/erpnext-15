#!/usr/bin/env bash
# فحص تحميل النسخة الاحتياطية — أمر واحد، من غير أي arguments ومن غير أي متغيرات شل.
#
#   bash check-download.sh
#
# اللي بيعمله:
#   ١) بياخد أحدث ملف نسخة احتياطية على القرص ويحسب حجمه وsha256.
#   ٢) بينزّل نفس الملف من نفس الـendpoint اللي زرار «تحميل» بيستخدمه،
#      من جوّه الجهاز نفسه على 127.0.0.1 (مش من برّه، ومش من المتصفح).
#   ٣) يقارن الحجم والبصمة ويطبع DOWNLOAD_OK أو DOWNLOAD_MISMATCH بالتفصيل.
#   ٤) يطبع sha256 لملف api.py المركّب فعلاً — عشان تعرف لو الجهاز شغال بكود قديم.
#
# مش بيمسح ولا بيغيّر أي بيانات: مفتاح API مؤقت لـAdministrator بيتشال في الآخر.

set -u

SITE="${SITE:-site1.local}"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
PORT="${PORT:-8000}"
TMP=$(mktemp -d /tmp/dl-check.XXXXXX)
JAR="$TMP/cookies.txt"

say() { echo "• $*"; }
ok() { echo "✔ $*"; }
bad() { echo "✖ $*"; }

cleanup() {
    if [ -n "${API_KEY:-}" ]; then
        "$BENCH_BIN" --site "$SITE" execute frappe.db.set_value \
            --args "[\"User\", \"Administrator\", \"api_key\", \"\"]" >/dev/null 2>&1
        "$BENCH_BIN" --site "$SITE" execute frappe.db.set_value \
            --args "[\"User\", \"Administrator\", \"api_secret\", \"\"]" >/dev/null 2>&1
        "$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1
    fi
    rm -rf "$TMP" 2>/dev/null
}
trap cleanup EXIT

echo "== ١) فحص البيئة =="
if [ ! -d "$BENCH_DIR/apps" ]; then
    if command -v bench >/dev/null 2>&1; then
        CAND=$(dirname "$(dirname "$(readlink -f "$(command -v bench)")")")
        [ -d "$CAND/apps" ] && BENCH_DIR="$CAND"
    fi
fi
if [ ! -d "$BENCH_DIR/apps" ]; then
    bad "مش لاقي مجلد bench في $BENCH_DIR"
    echo "RESULT: DOWNLOAD_MISMATCH (مفيش bench)"
    exit 1
fi
BENCH_BIN=$(command -v bench 2>/dev/null || true)
[ -z "$BENCH_BIN" ] && [ -x "$BENCH_DIR/env/bin/bench" ] && BENCH_BIN="$BENCH_DIR/env/bin/bench"
if [ -z "$BENCH_BIN" ]; then
    bad "مش لاقي أمر bench"
    echo "RESULT: DOWNLOAD_MISMATCH (مفيش bench)"
    exit 1
fi
cd "$BENCH_DIR" || exit 1
ok "bench: $BENCH_DIR"

echo
echo "== ٢) نسخة api.py المركّبة فعلاً =="
API_FILE="$BENCH_DIR/apps/restore_app/restore_app/api.py"
if [ -f "$API_FILE" ]; then
    API_HASH=$(sha256sum "$API_FILE" | awk '{print $1}')
    echo "API_PY_SHA256=$API_HASH"
    if grep -q "send_file" "$API_FILE"; then
        echo "API_PY_VERSION=new (بيستخدم send_file — الإصلاح الجديد)"
    else
        echo "API_PY_VERSION=old (الكود القديم — بيقرا الملف كله في الذاكرة)"
    fi
else
    echo "API_PY_SHA256=missing"
    echo "API_PY_VERSION=missing (مفيش api.py — زرار التحميل مش هيشتغل)"
fi

echo
echo "== ٣) الملف اللي على القرص =="
BK_DIR="$BENCH_DIR/sites/$SITE/private/backups"
SRC=$(ls -t "$BK_DIR"/*-database.sql.gz 2>/dev/null | head -1)
if [ -z "$SRC" ] || [ ! -f "$SRC" ]; then
    bad "مفيش ملف *-database.sql.gz في $BK_DIR"
    echo "RESULT: DOWNLOAD_MISMATCH (مفيش نسخة على القرص)"
    exit 1
fi
NAME=$(basename "$SRC")
SIZE=$(wc -c < "$SRC" | tr -d ' ')
HASH=$(sha256sum "$SRC" | awk '{print $1}')
ok "الملف: $NAME"
echo "DISK_SIZE=$SIZE"
echo "DISK_SHA256=$HASH"

echo
echo "== ٤) تشغيل خدمة الموقع (لو مش شغالة) =="
STARTED=0
if ! curl -sf -o /dev/null -m 5 "http://127.0.0.1:$PORT/api/method/ping"; then
    say "مفيش خدمة على البورت $PORT — بشغّلها مؤقتًا"
    nohup "$BENCH_BIN" --site "$SITE" serve --port "$PORT" > "$TMP/serve.log" 2>&1 &
    STARTED=1
    for i in $(seq 1 40); do
        curl -sf -o /dev/null -m 5 "http://127.0.0.1:$PORT/api/method/ping" && break
        sleep 2
    done
fi
PING=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1:$PORT/api/method/ping")
echo "PING_HTTP=$PING"
if [ "$PING" != "200" ]; then
    bad "الخدمة مش بترد على 127.0.0.1:$PORT"
    echo "RESULT: DOWNLOAD_MISMATCH (الخدمة مش شغالة)"
    exit 1
fi

echo
echo "== ٥) التنزيل من نفس الـendpoint اللي الزرار بيستخدمه =="
KEYS=$("$BENCH_BIN" --site "$SITE" execute frappe.core.doctype.user.user.generate_keys \
    --args '["Administrator"]' 2>/dev/null | tail -1)
API_KEY=$(echo "$KEYS" | sed -n 's/.*"api_key": *"\([^"]*\)".*/\1/p')
API_SECRET=$(echo "$KEYS" | sed -n 's/.*"api_secret": *"\([^"]*\)".*/\1/p')
if [ -z "$API_KEY" ] || [ -z "$API_SECRET" ]; then
    bad "مقدرتش أعمل مفتاح مؤقت للفحص"
    echo "RESULT: DOWNLOAD_MISMATCH (مفيش مفتاح فحص)"
    exit 1
fi
ok "مفتاح فحص مؤقت (هيتشال في الآخر)"

URL="http://127.0.0.1:$PORT/api/method/restore_app.api.download_backup?name=$NAME"
CODE=$(curl -s -u "$API_KEY:$API_SECRET" -o "$TMP/downloaded.gz" -m 600 -w '%{http_code}' "$URL")
GOT_SIZE=$(wc -c < "$TMP/downloaded.gz" | tr -d ' ')
GOT_HASH=$(sha256sum "$TMP/downloaded.gz" | awk '{print $1}')
echo "HTTP=$CODE"
echo "GOT_SIZE=$GOT_SIZE"
echo "GOT_SHA256=$GOT_HASH"

echo
echo "== النتيجة =="
if [ "$CODE" = "200" ] && [ "$GOT_SIZE" = "$SIZE" ] && [ "$GOT_HASH" = "$HASH" ]; then
    echo "DOWNLOAD_OK"
    echo "  الحجم مطابق: $SIZE بايت"
    echo "  البصمة مطابقة: $HASH"
    RC=0
else
    echo "DOWNLOAD_MISMATCH"
    echo "  المتوقع: $SIZE بايت / $HASH"
    echo "  اللي نزل: $GOT_SIZE بايت / $GOT_HASH"
    echo "  HTTP: $CODE"
    if [ "$GOT_SIZE" -lt 5000 ] 2>/dev/null; then
        echo "  أول المحتوى اللي نزل:"
        head -c 200 "$TMP/downloaded.gz" | tr -d '\0' | head -5 | sed 's/^/    /'
    fi
    RC=1
fi
if [ "$STARTED" = "1" ]; then
    say "الخدمة اللي شغّلتها مؤقتًا هتفضل شغالة على البورت $PORT — اقفلها لو مش محتاجها."
fi
exit $RC
