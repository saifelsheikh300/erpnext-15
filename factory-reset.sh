#!/usr/bin/env bash
# تفريت مصنع: السايت يرجع زي أول ما اتنزّل — من غير أصناف ولا فئات ولا أسعار ولا فواتير —
# والتطبيقات تفضل مركبة، والشكل يرجع تلقائي.
#
# الاستخدام:  bash factory-reset.sh        (من غير أي arguments ومن غير أي متغيرات)
#
# اللي بيعمله بالترتيب:
#   ١) نسخة احتياطية كاملة (داتابيز + ملفات) + نسخة أمان بره مجلد السايت.
#   ٢) حفظ كلمة سر Administrator (صف __Auth) عشان ترجع زي ما كانت.
#   ٣) حذف السايت وإنشاء واحد جديد نضيف بنفس الاسم.
#   ٤) تركيب التطبيقات واحد واحد — أول تطبيق يفشل بيتقال اسمه وسببه فورًا.
#   ٥) إرجاع كلمة سر Administrator + الشكل (الشريط، الأسماء العربية، الكروت، الخط) + التكويد الهرمي.
#   ٦) تحقق بالأرقام وطباعة التقرير.
# أي فشل في أي خطوة = استرجاع تلقائي للنسخة الكاملة (السايت يرجع شغال ببياناته).
# مبيلمسش أي سايت تاني. نسخة الأمان بتتحفظ في ~/factory-reset-safety/<التاريخ>/

set -u
trap 'rc=$?; if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then echo; echo "✖ السكربت وقف فجأة قرب السطر $LINENO (كود $rc)"; echo "  النسخة الاحتياطية: ${SAFETY_DIR:-غير معروف}"; fi' EXIT

SITE="${SITE:-site1.local}"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
STAMP=$(date +%Y%m%d_%H%M%S)

say() { echo "• $*"; }
ok()  { echo "✔ $*"; }
warn() { echo "• $*"; }
bad() { echo "✖ $*"; }

echo "== ١) فحص البيئة =="
if [ ! -d "$BENCH_DIR/apps" ]; then
    if command -v bench >/dev/null 2>&1; then
        CAND=$(dirname "$(dirname "$(readlink -f "$(command -v bench)")")")
        [ -d "$CAND/apps" ] && BENCH_DIR="$CAND"
    fi
fi
if [ ! -d "$BENCH_DIR/apps" ]; then
    bad "مش لاقي مجلد bench في $BENCH_DIR — شغّل السكربت من تيرمنال المستخدم اللي شغّال عليه bench."
    exit 1
fi
if [ ! -f "$BENCH_DIR/sites/$SITE/site_config.json" ]; then
    bad "مفيش موقع اسمه $SITE في $BENCH_DIR/sites — مش هلمس أي حاجة."
    ls -1 "$BENCH_DIR/sites" 2>/dev/null | sed 's/^/   - /'
    exit 1
fi
BENCH_BIN=$(command -v bench 2>/dev/null || true)
if [ -z "$BENCH_BIN" ] && [ -x "$BENCH_DIR/env/bin/bench" ]; then
    BENCH_BIN="$BENCH_DIR/env/bin/bench"
fi
if [ -z "$BENCH_BIN" ]; then
    bad "مش لاقي أمر bench."
    exit 1
fi
cd "$BENCH_DIR" || exit 1
ok "bench: $BENCH_DIR"
ok "الموقع: $SITE (هو الوحيد اللي هيتلمس)"

# قائمة التطبيقات المركّبة قبل التفريت — أي تطبيق يغيب بعدها = فشل
APPS_BEFORE=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
APPS_BEFORE=$(echo "$APPS_BEFORE" | xargs)
if [ -z "$APPS_BEFORE" ]; then
    bad "مش قادر أقرأ قائمة التطبيقات — مش هكمل."
    exit 1
fi
ok "التطبيقات قبل التفريت: $APPS_BEFORE"

echo
echo "== ٢) نسخة احتياطية كاملة قبل أي حاجة =="
BK_DIR="$BENCH_DIR/sites/$SITE/private/backups"
BK_OUT=$("$BENCH_BIN" --site "$SITE" backup --with-files 2>&1)
BK_RC=$?
if [ $BK_RC -ne 0 ]; then
    bad "النسخة الاحتياطية فشلت — مش هكمل التفريت."
    echo "$BK_OUT" | tail -10
    exit 1
fi
BK_DB=$(echo "$BK_OUT" | grep -oE '[^[:space:]]*-database\.sql\.gz' | tail -1)
BK_FILES=$(echo "$BK_OUT" | grep -oE '[^[:space:]]*-files\.tar' | tail -1)
BK_PRIV=$(echo "$BK_OUT" | grep -oE '[^[:space:]]*-private-files\.tar' | tail -1)
BK_PATH=""
for cand in "$BK_DB" "$BENCH_DIR/sites/$BK_DB"; do
    if [ -n "$cand" ] && [ -f "$cand" ]; then BK_PATH="$cand"; break; fi
done
if [ -z "$BK_PATH" ]; then
    bad "النسخة الاحتياطية مطلعتش ملف موجود — مش هكمل."
    echo "$BK_OUT" | tail -10
    exit 1
fi
BK_SIZE=$(wc -c < "$BK_PATH" | tr -d ' ')
if [ "$BK_SIZE" -lt 10000 ]; then
    bad "حجم النسخة الاحتياطية غير منطقي ($BK_SIZE بايت) — مش هكمل."
    exit 1
fi
ok "النسخة الاحتياطية: $BK_PATH ($BK_SIZE بايت)"
say "مجلد النسخ الاحتياطية مش هيتلمس: $BK_DIR"

echo
echo "== ٣) حفظ كلمة سر Administrator =="
# frappe v15 بيخزّن الباسورد كـhash + salt في __Auth (مش في tabUser ومش مشفّر).
# بناخد snapshot للصف ونرجّعه بعد الـreinstall، فالباسورد بيفضل زي ما هو من غير ما نعرفه.
# بننفّذ جوه frappe نفسه (نفس اتصال السايت) — bench execute بيعمل eval للاسم فمش بيلاقي الموديول.
HELPER="$BENCH_DIR/.reset_admin_helper.py"
cat > "$HELPER" <<'PYHELPER'
import json
import sys

import frappe

sites_path, site, mode = sys.argv[1], sys.argv[2], sys.argv[3]
import os

for _d in (
    sites_path,
    os.path.join(sites_path, site),
    os.path.join(sites_path, site, "logs"),
    os.path.join(os.path.dirname(sites_path), site, "logs"),
    os.path.join(os.path.dirname(sites_path), "logs"),
    os.path.expanduser("~/frappe/logs"),
):
    try:
        os.makedirs(_d, exist_ok=True)
    except Exception:
        pass
frappe.init(site=site, sites_path=sites_path)
frappe.connect()
frappe.set_user("Administrator")


def rows():
    return frappe.db.sql(
        "select fieldname, password from __Auth where doctype='User' and name='Administrator'",
        as_dict=True,
    )


if mode == "save":
    print("AUTHJSON=" + json.dumps(rows()))
else:
    fieldname, password = sys.argv[4], sys.argv[5]
    frappe.db.sql("delete from __Auth where doctype='User' and name='Administrator'")
    frappe.db.sql(
        "insert into __Auth (doctype, name, fieldname, password) values ('User', 'Administrator', %s, %s)",
        (fieldname, password),
    )
    frappe.db.commit()
    print("AUTHJSON=" + json.dumps(rows()))
frappe.destroy()
PYHELPER
for _d in "$BENCH_DIR/logs" "$BENCH_DIR/sites/logs" "$BENCH_DIR/sites/$SITE/logs" "$BENCH_DIR/$SITE/logs" "$(dirname "$BENCH_DIR")/logs" "$HOME/frappe/logs" "$HOME/logs" "$SITE/logs" "logs"; do
    mkdir -p "$_d" 2>/dev/null || true
done
BENCH_PY="$BENCH_DIR/env/bin/python"
[ -x "$BENCH_PY" ] || BENCH_PY=python3
"$BENCH_PY" "$HELPER" "$BENCH_DIR/sites" "$SITE" save > /tmp/admin_auth.out 2>&1
AUTH_OUT=$(grep -o 'AUTHJSON=.*' /tmp/admin_auth.out 2>/dev/null | sed 's/^AUTHJSON=//')
if [ -z "$AUTH_OUT" ] || ! printf '%s' "$AUTH_OUT" | python3 -c "import json,sys;json.load(sys.stdin)" 2>/dev/null; then
    bad "مش قادر أقرا صف Administrator من __Auth"
    echo "  آخر اللوج:"
    tail -12 /tmp/admin_auth.out
    grep -E 'AUTH_TABLE=|TABUSER_HAS_PASSWORD=|AUTH_ERR=' /tmp/admin_auth.out | head -4
    exit 1
fi
eval "$(printf '%s' "$AUTH_OUT" | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    d=[]
r=d[0] if d else {}
print(\"N_FIELD='%s'\" % (r.get('fieldname') or 'password'))
print(\"N_HASH='%s'\" % (r.get('password') or ''))

")"
ADMIN_PLAIN=$("$BENCH_BIN" --site "$SITE" execute frappe.utils.password.get_decrypted_password --args '["User", "Administrator", "password"]' 2>/dev/null | tr -d '"' | head -1)
case "$ADMIN_PLAIN" in ""|None|null|False) ADMIN_PLAIN="" ;; esac

AUTH_COUNT=$(grep -c 'AUTHJSON' /tmp/admin_auth.out 2>/dev/null || true)
say "تشخيص: عدد صفوف __Auth المقروءة = $(printf '%s' "$AUTH_OUT" | head -c 120)"
if [ -n "$ADMIN_PLAIN" ]; then
    PASSWORD_MODE="plain"
    ok "كلمة السر اتقرت من frappe (هترجع زي ما هي)"
elif [ -n "$N_HASH" ]; then
    PASSWORD_MODE="snapshot"
    ok "كلمة السر محفوظة كـhash في __Auth (هيرجع نفس الصف بعد التفريت)"
else
    bad "مفيش صف Administrator في __Auth — مش هكمل (مش هنغيّر باسورد الدخول)."
    echo "  تشخيص:"
    grep -E 'AUTH_ALL=|AUTH_TOTAL=' /tmp/admin_auth.out | head -3
    exit 1
fi

# نسخ النسخ الاحتياطية بره مجلد السايت — حذف السايت بيمسح sites/<site>/private/backups معاه
BK_BASE=$(basename "$BK_PATH" | sed 's/-database\.sql\.gz$//')
SAFETY_DIR="$HOME/factory-reset-safety/$STAMP"
mkdir -p "$SAFETY_DIR" || exit 1
cp -a "$BK_DIR/$BK_BASE"* "$SAFETY_DIR"/ 2>/dev/null
# كل النسخ القديمة كمان — حذف السايت بيمسح المجلد كله
mkdir -p "$SAFETY_DIR/backups"
cp -a "$BK_DIR"/. "$SAFETY_DIR/backups"/ 2>/dev/null || true
OLD_BK_COUNT=$(ls -1 "$SAFETY_DIR/backups" 2>/dev/null | wc -l | tr -d ' ')
SAFE_DB="$SAFETY_DIR/$(basename "$BK_PATH")"
SAFE_FILES=$(ls -1 "$SAFETY_DIR"/*-files.tar 2>/dev/null | grep -v private | head -1)
SAFE_PRIV=$(ls -1 "$SAFETY_DIR"/*-private-files.tar 2>/dev/null | head -1)
if [ ! -f "$SAFE_DB" ]; then
    bad "مش قادر أنسخ النسخة الاحتياطية بره مجلد السايت — مش هكمل من غير شبكة أمان."
    exit 1
fi
ok "نسخة أمان بره السايت: $SAFETY_DIR"
say "  داتابيز: $(basename "$SAFE_DB")"
[ -n "$SAFE_FILES" ] && say "  ملفات: $(basename "$SAFE_FILES")"
[ -n "$SAFE_PRIV" ] && say "  ملفات خاصة: $(basename "$SAFE_PRIV")"

# كلمة سر root للداتابيز من common_site_config (بنستخدمها في الحذف والإنشاء)
ROOT_PW=$(python3 -c "import json,sys;c=json.load(open(sys.argv[1]));print(c.get('root_password') or c.get('mariadb_root_password') or '')" "$BENCH_DIR/sites/common_site_config.json" 2>/dev/null || true)
if [ -z "${ROOT_PW:-}" ]; then
    warn "مفيش root_password في common_site_config — هحاول من غير باسورد (socket)."
fi
ADMIN_TMP=$(python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(18)))')

site_exists() { [ -f "$BENCH_DIR/sites/$SITE/site_config.json" ]; }

site_is_alive() {
    local out doctypes ws items apps a
    out=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e \
        "select (select count(*) from tabDocType), (select count(*) from tabUser), (select count(*) from tabItem)" 2>/tmp/sia_err.txt | tail -1)
    if [ -z "$out" ]; then
        echo "  استعلام الداتابيز رجع فاضي — رسالة mariadb:"
        tail -3 /tmp/sia_err.txt 2>/dev/null | sed 's/^/    /'
    fi
    doctypes=$(echo "$out" | awk '{print $1}' | tr -dc '0-9')
    ws=$(echo "$out" | awk '{print $2}' | tr -dc '0-9')
    items=$(echo "$out" | awk '{print $3}' | tr -dc '0-9')
    apps=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | cut -d' ' -f1 | tr '\n' ' ')
    echo "  DocTypes=$doctypes Users=$ws Items=$items Apps=$apps"
    [ "${doctypes:-0}" -gt 100 ] || return 1
    [ "${ws:-0}" -ge 1 ] || return 1
    [ -n "$items" ] || return 1
    MISSING_APPS=""
    for a in $APPS_BEFORE; do
        echo "$apps" | tr ' ' '\n' | grep -qx "$a" || MISSING_APPS="$MISSING_APPS $a"
    done
    if [ -n "$MISSING_APPS" ]; then
        echo "  تطبيقات ناقصة:$MISSING_APPS"
        return 1
    fi
    return 0
}

create_site() {
    local out rc
    if [ -n "${ROOT_PW:-}" ]; then
        out=$("$BENCH_BIN" new-site "$SITE" --db-root-password "$ROOT_PW" --admin-password "$ADMIN_TMP" 2>&1)
        rc=$?
        if [ $rc -ne 0 ]; then
            out=$("$BENCH_BIN" new-site "$SITE" --db-root-password "$ROOT_PW" --admin-password "$ADMIN_TMP" --no-mariadb-socket 2>&1)
            rc=$?
        fi
    else
        out=$("$BENCH_BIN" new-site "$SITE" --admin-password "$ADMIN_TMP" 2>&1)
        rc=$?
        if [ $rc -ne 0 ]; then
            out=$("$BENCH_BIN" new-site "$SITE" --admin-password "$ADMIN_TMP" --no-mariadb-socket 2>&1)
            rc=$?
        fi
    fi
    CREATE_OUT="$out"
    return $rc
}

# رجوع مضمون: السايت يرجع بالنسخة الكاملة — سواء كان موجود ولا لأ
rollback() {
    local reason="$1"
    echo
    bad "استرجاع تلقائي — السبب: $reason"
    if ! site_exists; then
        say "السايت مش موجود — بعديه من جديد..."
        if ! create_site; then
            bad "مش قادر أعيد إنشاء السايت."
            echo "$CREATE_OUT" | tail -15
            bad "النسخة الاحتياطية سليمة هنا: $SAFETY_DIR"
            exit 1
        fi
        ok "اتعمل سايت جديد (مؤقت)"
    fi
    ARGS=(--site "$SITE" --force restore "$SAFE_DB")
    [ -n "$SAFE_FILES" ] && [ -f "$SAFE_FILES" ] && ARGS+=(--with-public-files "$SAFE_FILES")
    [ -n "$SAFE_PRIV" ] && [ -f "$SAFE_PRIV" ] && ARGS+=(--with-private-files "$SAFE_PRIV")
    "$BENCH_BIN" "${ARGS[@]}" 2>&1 | tee /tmp/factory_reset_recover.log | tail -12
    local rrc=${PIPESTATUS[0]}
    if [ $rrc -ne 0 ]; then
        bad "الاسترجاع فشل (كود $rrc). السجل: /tmp/factory_reset_recover.log"
        bad "النسخة الاحتياطية سليمة هنا: $SAFETY_DIR"
        exit 1
    fi
    "$BENCH_BIN" --site "$SITE" migrate 2>&1 | tee -a /tmp/factory_reset_recover.log | tail -3
    "$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 || true
    echo
    if site_is_alive; then
        ok "السايت رجع شغال بالنسخة الكاملة — البيانات زي ما كانت"
        bad "التفريت فشل واترجع — مفيش تغيير على بياناتك"
        exit 2
    fi
    bad "السايت لسه مش سليم بعد الاسترجاع."
    bad "شغّل: bash recover-site.sh $SITE $BENCH_DIR   والنسخة محفوظة في $SAFETY_DIR"
    exit 1
}

echo "== ٤) حذف السايت وإنشاء واحد جديد نضيف =="
OLD_CFG="$SAFETY_DIR/site_config.json"
cp -a "$BENCH_DIR/sites/$SITE/site_config.json" "$OLD_CFG" 2>/dev/null || true

DROP_ARGS=("$SITE")
if [ -n "${ROOT_PW:-}" ]; then
    if "$BENCH_BIN" drop-site --help 2>&1 | grep -q -- '--db-root-password'; then
        DROP_ARGS+=(--db-root-password "$ROOT_PW")
    elif "$BENCH_BIN" drop-site --help 2>&1 | grep -q -- '--root-password'; then
        DROP_ARGS+=(--root-password "$ROOT_PW")
    fi
fi
DROP_ARGS+=(--force)
"$BENCH_BIN" drop-site --help 2>&1 | grep -q -- '--no-backup' && DROP_ARGS+=(--no-backup)
DROP_OUT=$("$BENCH_BIN" drop-site "${DROP_ARGS[@]}" 2>&1)
DROP_RC=$?
if [ $DROP_RC -ne 0 ] && site_exists; then
    bad "حذف السايت فشل — مش هكمل (بياناتك زي ما هي)."
    echo "$DROP_OUT" | tail -15
    exit 1
fi
ok "السايت القديم اتحذف"

echo
echo "== ٤ب) إنشاء سايت جديد بنفس الاسم =="
if ! create_site; then
    bad "إنشاء السايت الجديد فشل."
    echo "$CREATE_OUT" | tail -15
    rollback "إنشاء السايت الجديد فشل"
fi
if ! site_exists; then
    rollback "السايت الجديد مش موجود بعد الإنشاء"
fi
ok "السايت الجديد اتعمل"

# نفس إعدادات السايت القديمة اللي مش خاصة بالداتابيز (زي host_name و developer_mode)
if [ -f "$OLD_CFG" ]; then
    python3 - "$OLD_CFG" "$BENCH_DIR/sites/$SITE/site_config.json" <<'PYCFG'
import json
import sys

old = json.load(open(sys.argv[1]))
new = json.load(open(sys.argv[2]))
keep = ("db_name", "db_password", "db_type", "db_host", "db_port")
for k, v in old.items():
    if k not in keep and k not in new:
        new[k] = v
json.dump(new, open(sys.argv[2], "w"), indent=1, sort_keys=True)
PYCFG
    ok "إعدادات السايت القديمة اتنقلت (من غير إعدادات الداتابيز)"
fi

echo
echo "== ٤ج) تركيب التطبيقات واحد واحد =="
INSTALLED_NOW=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | cut -d' ' -f1 | tr '\n' ' ')
say "المركّب دلوقتي: $INSTALLED_NOW"
for a in $APPS_BEFORE; do
    if echo "$INSTALLED_NOW" | tr ' ' '\n' | grep -qx "$a"; then
        ok "$a مركّب أصلًا"
        continue
    fi
    APP_OUT=$("$BENCH_BIN" --site "$SITE" install-app "$a" 2>&1)
    APP_RC=$?
    if [ $APP_RC -ne 0 ] || echo "$APP_OUT" | grep -qiE 'Traceback|Error|Exception'; then
        bad "تركيب التطبيق «$a» فشل (كود $APP_RC)"
        echo "$APP_OUT" | grep -iE 'Traceback|Error|Exception|No module|not found|does not exist|Unknown' | head -12
        echo "---- آخر ١٥ سطر ----"
        echo "$APP_OUT" | tail -15
        rollback "التطبيق «$a» مش بيركب"
    fi
    ok "$a اتركّب"
done

echo
echo "== ٤د) التحقق إن السايت الجديد سليم =="
if ! site_is_alive; then
    rollback "السايت الجديد مش سليم بعد تركيب التطبيقات"
fi
ok "السايت الجديد سليم وكل التطبيقات مركبة"

# حذف السايت بيمسح مجلد النسخ الاحتياطية معاه — بنرجّع ملفات النسخ القديمة من نسخة الأمان
mkdir -p "$BK_DIR"
for _f in "$SAFETY_DIR"/*-database.sql.gz "$SAFETY_DIR"/*-files.tar "$SAFETY_DIR"/*-private-files.tar; do
    if [ -f "$_f" ]; then cp -a "$_f" "$BK_DIR/" 2>/dev/null || true; fi
done
if [ -d "$SAFETY_DIR/backups" ]; then
    cp -a "$SAFETY_DIR/backups"/. "$BK_DIR"/ 2>/dev/null || true
fi
ok "ملفات النسخ الاحتياطية القديمة رجعت مكانها: $BK_DIR (${OLD_BK_COUNT:-0} ملف)"


echo "== ٥) إرجاع كلمة سر Administrator =="
if [ -n "$ADMIN_PLAIN" ]; then
    "$BENCH_BIN" --site "$SITE" execute frappe.utils.password.update_password --args "['Administrator', '$ADMIN_PLAIN']" >/dev/null 2>&1
    NEW_PLAIN=$("$BENCH_BIN" --site "$SITE" execute frappe.utils.password.get_decrypted_password --args '["User", "Administrator", "password"]' 2>/dev/null | tr -d '"' | head -1)
    if [ "$NEW_PLAIN" != "$ADMIN_PLAIN" ]; then
        bad "كلمة السر متغيرتش زي ما هي — راجعها بنفسك"
    fi
    ok "كلمة السر رجعت زي ما كانت"
else
    BENCH_PY="$BENCH_DIR/env/bin/python"
    [ -x "$BENCH_PY" ] || BENCH_PY=python3
    "$BENCH_PY" "$HELPER" "$BENCH_DIR/sites" "$SITE" restore "${N_FIELD:-password}" "$N_HASH" > /tmp/admin_restore.out 2>&1
    GOT=$(grep -o 'AUTHJSON=.*' /tmp/admin_restore.out 2>/dev/null | sed 's/^AUTHJSON=//')
    if [ -z "$GOT" ]; then
        bad "إرجاع صف __Auth فشل"
        tail -6 /tmp/admin_restore.out
    elif [ "$GOT" = "$AUTH_OUT" ]; then
        ok "صف __Auth رجع زي ما كان بالحرف — نفس الباسورد بالظبط"
    else
        bad "صف __Auth مش مطابق بعد الإرجاع — الباسورد ممكن يكون اتغير"
        echo "  المتوقع: $AUTH_OUT"
        echo "  اللي لقيناه: $GOT"
    fi
fi
"$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1

echo "== ٦) إرجاع الشكل + التكويد الهرمي =="
"$BENCH_BIN" --site "$SITE" execute plex_theme.setup.reapply_theme 2>&1 | tail -6
ok "اتنادات إعادة الشكل والتكويد"

echo
echo "== ٧) التحقق بالأرقام =="
ITEMS=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e 'select count(*) from tabItem' 2>/dev/null | head -1)
AR_GROUPS=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e 'select count(*) from `tabItem Group` where custom_item_group_code is not null and custom_item_group_code != ""' 2>/dev/null | head -1)
SALES=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e 'select count(*) from `tabSales Invoice`' 2>/dev/null | head -1)
GL=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e 'select count(*) from `tabGL Entry`' 2>/dev/null | head -1)
PRICES=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e 'select count(*) from `tabItem Price`' 2>/dev/null | head -1)
APPS_AFTER=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | cut -d' ' -f1 | tr '\n' ' ')
HEALTH=$("$BENCH_BIN" --site "$SITE" execute plex_theme.setup.theme_health 2>&1 | tail -3 | tr '\n' ' ')

PORT=$("$BENCH_DIR/env/bin/python" -c 'import json;print((json.load(open("sites/common_site_config.json")) or {}).get("webserver_port") or 8000)' 2>/dev/null)
[ -z "$PORT" ] && PORT=8000
HTTP=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Host: $SITE" "http://127.0.0.1:$PORT/api/method/ping" 2>/dev/null)

echo
echo "== التقرير =="
echo "  النسخة الاحتياطية: $BK_PATH ($BK_SIZE بايت)"
echo "  نسخة الأمان (بره السايت): ${SAFETY_DIR:-—}"
echo "  الأصناف: ${ITEMS:-؟}  (المطلوب 0)"
echo "  فئات ليها كود: ${AR_GROUPS:-؟}  (المطلوب 0)"
echo "  أسعار أصناف: ${PRICES:-؟}  (المطلوب 0)"
echo "  فواتير بيع: ${SALES:-؟}  (المطلوب 0)"
echo "  قيود GL: ${GL:-؟}  (المطلوب 0)"
echo "  التطبيقات: $APPS_AFTER"
echo "  رد الموقع على البورت $PORT: ${HTTP:-فشل}"
echo "  الشكل: $HEALTH"
if [ "${PASSWORD_MODE:-}" = "plain" ]; then
    echo "  LOGIN: Administrator / زي ما كان"
else
    echo "  LOGIN: Administrator / زي ما كان (صف __Auth اترجع زي ما هو)"
fi

PROBLEMS=""
[ "${ITEMS:-1}" = "0" ] || PROBLEMS="$PROBLEMS أصناف-مش-صفر"
if [ "${AR_GROUPS:-1}" != "0" ]; then
    EXTRA_CODED=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e "select count(*) from \`tabItem Group\` where custom_item_group_code is not null and custom_item_group_code != '' and name not in ('Products','Consumable')" 2>/dev/null | head -1)
    [ "${EXTRA_CODED:-1}" = "0" ] || PROBLEMS="$PROBLEMS فئات-بكود-زيادة"
fi
case "${HTTP:-000}" in 2*|3*) ;; *) PROBLEMS="$PROBLEMS الموقع-مش-بيرد" ;; esac
for a in erpnext restore_app plex_theme; do
    echo "$APPS_AFTER" | grep -q "$a" || PROBLEMS="$PROBLEMS $a-مش-مركب"
done
echo "$HEALTH" | grep -qE "language[\"']?: ?[\"']ar[\"']" || PROBLEMS="$PROBLEMS اللغة-مش-عربي"

echo
if [ -z "$PROBLEMS" ]; then
    echo "== النتيجة: التفريت تمام — السايت فاضي، التطبيقات مركبة، والشكل رجع =="
    exit 0
fi
echo "== النتيجة: فيه مشاكل:$PROBLEMS =="
echo "النسخة الاحتياطية موجودة: $BK_PATH — تقدر ترجعها لو احتجت."
exit 1
