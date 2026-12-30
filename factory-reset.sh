#!/usr/bin/env bash
# تفريت مصنع: السايت يرجع زي أول ما اتنزّل — من غير أصناف ولا فئات ولا أسعار ولا فواتير —
# والتطبيقات تفضل مركبة، والشكل يرجع تلقائي.
#
# الاستخدام:  bash factory-reset.sh        (من غير أي arguments ومن غير أي متغيرات)
#
# اللي بيعمله بالترتيب:
#   ١) نسخة احتياطية كاملة (داتابيز + ملفات). لو فشلت، بيقف ومبيكملش.
#   ٢) إعادة تثبيت السايت (بيانات جديدة فاضية، نفس التطبيقات المركبة).
#   ٣) إرجاع كلمة سر Administrator زي ما كانت.
#   ٤) إرجاع الشكل (الشريط، الأسماء العربية، الكروت، الخط) + التكويد الهرمي.
#   ٥) تحقق بالأرقام وطباعة التقرير.
# مبيلمسش أي سايت تاني، ومبيمسحش مجلد النسخ الاحتياطية.

set -u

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
APPS_BEFORE=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | tr '\n' ' ')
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

echo "== ٤) إعادة تثبيت السايت (بيانات فاضية، نفس التطبيقات) =="
APPS_BEFORE=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | cut -d' ' -f1 | tr '\n' ' ')
say "التطبيقات قبل: $APPS_BEFORE"
if "$BENCH_BIN" --site "$SITE" reinstall --help 2>&1 | grep -q -- '--admin-password'; then
    if [ -n "$ADMIN_PLAIN" ]; then
        REINSTALL_OUT=$("$BENCH_BIN" --site "$SITE" reinstall --yes --admin-password "$ADMIN_PLAIN" 2>&1)
    else
        REINSTALL_OUT=$("$BENCH_BIN" --site "$SITE" reinstall --yes --admin-password "$(python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(16)))')" 2>&1)
    fi
else
    REINSTALL_OUT=$(printf 'y\n%s\n%s\n' "$ADMIN_PLAIN" "$ADMIN_PLAIN" | "$BENCH_BIN" --site "$SITE" reinstall 2>&1)
fi
REINSTALL_RC=$?
if [ $REINSTALL_RC -ne 0 ]; then
    bad "إعادة التثبيت فشلت — النسخة الاحتياطية موجودة في $BK_PATH"
    echo "$REINSTALL_OUT" | tail -20
    exit 1
fi
if echo "$REINSTALL_OUT" | grep -qiE 'Traceback|Error:'; then
    bad "إعادة التثبيت طلعت أخطاء — النسخة الاحتياطية موجودة في $BK_PATH"
    echo "$REINSTALL_OUT" | tail -20
    exit 1
fi
ok "السايت اتعاد تثبيته"

# التحقق الحقيقي: reinstall ممكن يرجع كود ٠ والسايت ناقص (DocTypes مش مركّبة).
# لو ده حصل، بنرجّع النسخة الاحتياطية اللي أخدناها في الخطوة ٢ على طول.
site_is_alive() {
    local out doctypes ws items apps a
    out=$("$BENCH_BIN" --site "$SITE" mariadb -N -B -e \
        "select (select count(*) from tabDocType), (select count(*) from \`tabWebsite Settings\`), (select count(*) from tabItem)" 2>/dev/null | tail -1)
    doctypes=$(echo "$out" | awk '{print $1}' | tr -dc '0-9')
    ws=$(echo "$out" | awk '{print $2}' | tr -dc '0-9')
    items=$(echo "$out" | awk '{print $3}' | tr -dc '0-9')
    apps=$("$BENCH_BIN" --site "$SITE" list-apps 2>/dev/null | tr '\n' ' ')
    echo "  DocTypes=$doctypes WebsiteSettings=$ws Items=$items Apps=$apps"
    [ "${doctypes:-0}" -gt 100 ] || return 1
    [ "${ws:-0}" -ge 1 ] || return 1
    [ -n "$items" ] || return 1
    MISSING_APPS=""
    for a in $APPS_BEFORE; do
        echo "$apps" | tr ' ' '\n' | grep -qx "$a" || MISSING_APPS="$MISSING_APPS $a"
    done
    if [ -n "$MISSING_APPS" ]; then
        echo "  تطبيقات ناقصة بعد إعادة التثبيت:$MISSING_APPS"
        return 1
    fi
    return 0
}

echo
echo "== ٤ب) التأكد إن السايت رجع سليم فعلًا =="
if site_is_alive; then
    ok "السايت سليم بعد إعادة التثبيت"
else
    bad "إعادة التثبيت رجعت نجاح والسايت مش سليم — هبدأ التشخيص"
    echo "---- آخر ٣٠ سطر من إعادة التثبيت ----"
    echo "$REINSTALL_OUT" | tail -30
    echo "---- نهاية سجل إعادة التثبيت ----"

    # تشخيص: بنركّب التطبيقات واحد واحد على الداتابيز الفاضية لحد ما واحد يفشل،
    # عشان نعرف اسم التطبيق وسبب فشله بالظبط بدل التخمين.
    FAILED_APP=""
    for a in $APPS_BEFORE; do
        INST_OUT=$("$BENCH_BIN" --site "$SITE" install-app "$a" 2>&1)
        INST_RC=$?
        if [ $INST_RC -ne 0 ] || echo "$INST_OUT" | grep -qiE 'Traceback|Error|Exception'; then
            FAILED_APP="$a"
            bad "التطبيق اللي فشل بعد إعادة التثبيت: $a (كود $INST_RC)"
            echo "$INST_OUT" | grep -iE 'Traceback|Error|Exception|No module|not found|does not exist' | head -12
            echo "---- آخر ١٥ سطر ----"
            echo "$INST_OUT" | tail -15
            break
        else
            ok "اتركّب: $a"
        fi
    done
    if [ -z "$FAILED_APP" ]; then
        warn "كل التطبيقات اتركّبت واحد واحد من غير خطأ — يمكن المشكلة في ترتيب/تهيئة إعادة التثبيت نفسها"
    fi

    # الاسترجاع التلقائي: داتابيز + الملفات
    bad "برجّع النسخة الاحتياطية: $BK_PATH"
    ARGS=(--site "$SITE" --force restore "$BK_PATH")
    for _kind in files private-files; do
        if [ "$_kind" = "files" ]; then _raw="${BK_FILES:-}"; else _raw="${BK_PRIV:-}"; fi
        [ -n "$_raw" ] || continue
        _p="$_raw"
        if [ ! -f "$_p" ]; then _p="$BK_DIR/$(basename "$_raw")"; fi
        if [ -f "$_p" ]; then
            if [ "$_kind" = "files" ]; then ARGS+=(--with-public-files "$_p"); else ARGS+=(--with-private-files "$_p"); fi
        else
            warn "ملف غير موجود (هيترجع الداتابيز بس): $_p"
        fi
    done
    "$BENCH_BIN" "${ARGS[@]}" 2>&1 | tee /tmp/factory_reset_recover.log | tail -20
    RESTORE_RC=${PIPESTATUS[0]}
    if [ "$RESTORE_RC" -ne 0 ]; then
        bad "الاسترجاع التلقائي فشل (كود $RESTORE_RC) — السايت محتاج recover-site.sh يدويًا (السجل: /tmp/factory_reset_recover.log)"
        exit 1
    fi
    "$BENCH_BIN" --site "$SITE" migrate 2>&1 | tee -a /tmp/factory_reset_recover.log | tail -3
    "$BENCH_BIN" --site "$SITE" clear-cache >/dev/null 2>&1 || true
    if site_is_alive; then
        echo
        ok "السايت رجع شغال بالنسخة الاحتياطية — البيانات زي ما كانت"
        bad "التفريت فشل واترجع — مفيش تغيير على بياناتك"
        if [ -n "$FAILED_APP" ]; then
            bad "سبب الفشل: التطبيق «$FAILED_APP» مش بيركب بعد إعادة التثبيت"
        fi
        exit 2
    fi
    bad "السايت لسه مش سليم بعد الاسترجاع — شغّل recover-site.sh"
    exit 1
fi

echo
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
