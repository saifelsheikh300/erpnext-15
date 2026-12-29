#!/usr/bin/env bash
# تركيب التكويد الهرمي لأكواد الأصناف — إعداد بس، من غير أي لمس للأصناف ولا أي استيراد.
# الاستخدام:  bash install-item-codes.sh        (من غير أي arguments ومن غير أي تفاعل)
# مكرّر بأمان: تشغّله مرة أو عشر مرات، النتيجة واحدة.

set -u

SITE="${SITE:-site1.local}"
BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
TMP=$(mktemp -d /tmp/item-codes.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

say() { echo "• $*"; }
ok()  { echo "✔ $*"; }
bad() { echo "✖ $*"; }

echo "== ١) فحص البيئة =="
if [ ! -d "$BENCH_DIR" ]; then
    # ممكن bench يكون في مكان تاني — نجرّب نستنتجه من الأمر نفسه
    if command -v bench >/dev/null 2>&1; then
        CAND=$(dirname "$(dirname "$(readlink -f "$(command -v bench)")")")
        [ -d "$CAND/apps" ] && BENCH_DIR="$CAND"
    fi
fi
if [ ! -d "$BENCH_DIR" ] || [ ! -d "$BENCH_DIR/apps" ]; then
    bad "مش لاقي مجلد bench. شغّل السكربت من تيرمنال المستخدم اللي شغّال عليه bench، أو قولّي المسار:"
    echo "   BENCH_DIR=/path/to/frappe-bench bash install-item-codes.sh"
    exit 1
fi
ok "bench: $BENCH_DIR"

if [ ! -f "$BENCH_DIR/sites/$SITE/site_config.json" ]; then
    bad "مفيش موقع اسمه $SITE في $BENCH_DIR/sites"
    say "المواقع الموجودة:"
    ls -1 "$BENCH_DIR/sites" 2>/dev/null | grep -v -E '^(assets|apps.txt|common_site_config.json|apps)$' | sed 's/^/   - /'
    echo "   لو اسم الموقع مختلف: SITE=اسم-الموقع bash install-item-codes.sh"
    exit 1
fi
ok "الموقع: $SITE"

PYBIN="$BENCH_DIR/env/bin/python"
if [ ! -x "$PYBIN" ]; then
    bad "مفيش $PYBIN — المسار مش bench صحيح"
    exit 1
fi

echo
echo "== ٢) server_script_enabled في common_site_config.json =="
COMMON="$BENCH_DIR/sites/common_site_config.json"
"$PYBIN" - "$COMMON" <<'PYCFG'
import json, os, sys, tempfile
path = sys.argv[1]
conf = {}
if os.path.exists(path):
    with open(path, encoding="utf-8") as h:
        conf = json.load(h) or {}
before = conf.get("server_script_enabled")
if before in (1, "1", True):
    print("✔ كان متفعّل بالفعل (server_script_enabled = %r) — مش هتغيّر حاجة" % (before,))
    raise SystemExit(0)
conf["server_script_enabled"] = 1
d = os.path.dirname(path)
fd, tmp = tempfile.mkstemp(dir=d, prefix=".common_site_config.")
with os.fdopen(fd, "w", encoding="utf-8") as h:
    json.dump(conf, h, indent=1, sort_keys=True, ensure_ascii=False)
    h.write("\n")
os.replace(tmp, path)          # ذرّي: إما الملف القديم أو الجديد، مش نص-نص
print("✔ اتكتب server_script_enabled = 1 في " + path + " (باقي المفاتيح زي ما هي: " + str(len(conf)) + " مفتاح)")
PYCFG
if [ $? -ne 0 ]; then
    bad "مقدرتش أكتب common_site_config.json — مش هكمل."
    exit 1
fi

echo
echo "== ٣) الحقول والسكربت وأكواد الفئات =="
cat > "$TMP/item_codes.py" <<'PYEOF'
import json, os, sys
import frappe

SITE = os.environ["IC_SITE"]
SITES = os.environ["IC_SITES"]

FIELDS = [
    {"dt": "Item Group", "fieldname": "custom_item_group_code", "fieldtype": "Data",
     "label": "كود المجموعة", "length": 2, "insert_after": "item_group_name", "in_list_view": 1},
    {"dt": "Stock Settings", "fieldname": "custom_item_code_mode", "fieldtype": "Select",
     "label": "طريقة كود السلعة", "options": "Hierarchical\nPlain", "default": "Hierarchical",
     "insert_after": "item_naming_by"},
]

# مفيش قايمة فئات ثابتة: بنقرا الفئات من القاعدة نفسها (أي اسم، أي لغة) ونرتبها أبجديًا.
# الرئيسية بتاخد 01..N، والفرعية بتاخد 01..N جوه كل أب. أي كود موجود مش بيتغيّر.
# لو عايز ترتيب مخصص: حط ملف اسمه item-group-codes.json جنب السكربت بالشكل:
#   {"groups": [{"name": "مشروبات", "code": "01"}, ...]}
ROOT_GROUP = "All Item Groups"
OVERRIDE_FILE = os.environ.get("IC_OVERRIDE") or ""

SERVER_SCRIPT = r'''if not doc.item_code:
    mode = frappe.db.get_single_value("Stock Settings", "custom_item_code_mode") or "Hierarchical"
    if mode == "Plain":
        row = frappe.db.sql("select max(cast(item_code as unsigned)) from tabItem where item_code regexp %s", ("^[0-9]{4}$",))
        max_serial = (row and row[0][0]) or 0
        doc.item_code = str(int(max_serial) + 1).zfill(4)
    else:
        group = doc.item_group
        codes = []
        while group and len(codes) < 2:
            code = frappe.db.get_value("Item Group", group, "custom_item_group_code")
            if code:
                codes.append(str(code).strip())
            group = frappe.db.get_value("Item Group", group, "parent_item_group")
        if codes:
            if len(codes) == 1:
                codes = [codes[0], "01"]
            prefix = codes[-1] + codes[0]
            existing = frappe.get_all("Item", filters={"item_code": ["like", prefix + "%"]}, pluck="item_code")
            max_serial = 0
            for code in existing:
                tail = str(code)[len(prefix):]
                if tail.isdigit():
                    max_serial = max(max_serial, int(tail))
            doc.item_code = prefix + str(max_serial + 1).zfill(4)
'''


def _code_for(index):
    return str(index).zfill(2) if index < 100 else str(index)


def assign_group_codes(out):
    """أكواد الفئات: الرئيسية أبجديًا 01..N، والفرعية أبجديًا 01..N جوه كل أب.
    أي فئة ليها كود بالفعل بتتسيب زي ما هي. بيرجع كل الفئات مع الأب والكود والملاحظة."""
    rows = frappe.get_all("Item Group",
                          fields=["name", "parent_item_group", "custom_item_group_code"],
                          order_by="name asc")
    by_parent = {}
    for r in rows:
        if r["name"] == ROOT_GROUP:
            continue
        by_parent.setdefault(r["parent_item_group"] or "", []).append(r)

    override = {}
    if OVERRIDE_FILE and os.path.exists(OVERRIDE_FILE):
        try:
            with open(OVERRIDE_FILE, encoding="utf-8") as h:
                data = json.load(h)
            for row in (data.get("groups") if isinstance(data, dict) else data) or []:
                if isinstance(row, dict) and row.get("name") and row.get("code"):
                    override[str(row["name"])] = str(row["code"]).strip()
            print("ملف ترتيب مخصص: " + OVERRIDE_FILE + " (" + str(len(override)) + " فئة)")
        except Exception as e:
            print("⚠ مقدرتش أقرا ملف الترتيب المخصص (" + str(e) + ") — هكمّل بالترتيب الأبجدي من القاعدة")

    result = []

    def set_code(name, have, parent, counter):
        if have:
            out["kept"].append((name, have))
            result.append({"name": name, "parent": parent, "code": have, "note": "كان ليه كود — زي ما هو"})
            return
        if name in override:
            code = override[name]
        else:
            code = _code_for(counter[0])
            counter[0] += 1
        frappe.db.set_value("Item Group", name, "custom_item_group_code", code)
        out["coded"].append((name, code))
        result.append({"name": name, "parent": parent, "code": code, "note": "اتكوّد دلوقتي"})

    roots = sorted(by_parent.get("", []) + by_parent.get(ROOT_GROUP, []), key=lambda r: r["name"])
    main_counter = [1]
    for r in roots:
        set_code(r["name"], r["custom_item_group_code"], ROOT_GROUP, main_counter)
        sub_counter = [1]
        for k in sorted(by_parent.get(r["name"], []), key=lambda k: k["name"]):
            set_code(k["name"], k["custom_item_group_code"], r["name"], sub_counter)
            deep_counter = [1]
            for g in sorted(by_parent.get(k["name"], []), key=lambda x: x["name"]):
                set_code(g["name"], g["custom_item_group_code"], k["name"], deep_counter)
    return result


def main():
    # init_db=False عشان frappe ميعملش اتصال قبل ما نظبط المسارات: من غير كده frappe
    # بيحسب مسار اللوج من الـcwd ويفشل لو مجلد logs مش موجود (زي بيئات CI).
    # بننشئ مجلدات اللوج في كل الأماكن اللي frappe ممكن يحسبها، لأن frappe بيفتح
    # لوج الداتابيز أول ما يتصل ويفشل لو المجلد مش موجود (زي بيئات CI).
    for d in (os.path.join(SITES, SITE, "logs"), os.path.join(SITES, "logs"),
              os.path.join(os.getcwd(), SITE, "logs"), os.path.join(os.getcwd(), "logs"),
              os.path.join(os.path.dirname(os.getcwd()), "logs"),
              os.path.expanduser("~/frappe/logs"), os.path.expanduser("~/frappe/frappe-bench/logs")):
        try:
            os.makedirs(d, exist_ok=True)
        except Exception:
            pass
    frappe.init(site=SITE, sites_path=SITES)
    try:
        frappe.local.sites_path = SITES
        frappe.local.site_path = os.path.join(SITES, SITE)
    except Exception:
        pass
    frappe.connect()
    frappe.set_user("Administrator")
    out = {"fields_created": [], "fields_existing": [], "script": "", "coded": [], "kept": []}

    for f in FIELDS:
        name = f["dt"] + "-" + f["fieldname"]
        if frappe.db.exists("Custom Field", name):
            out["fields_existing"].append(name)
            continue
        d = frappe.new_doc("Custom Field")
        d.update(f)
        d.insert(ignore_permissions=True)
        out["fields_created"].append(name)

    ss_name = "Item Code Auto Hierarchical"
    payload = {"script_type": "DocType Event", "doctype_event": "Before Insert",
               "reference_doctype": "Item", "script": SERVER_SCRIPT, "disabled": 0}
    if frappe.db.exists("Server Script", ss_name):
        d = frappe.get_doc("Server Script", ss_name)
        d.update(payload)
        d.flags.ignore_permissions = True
        d.save()
        out["script"] = "اتحدّث"
    else:
        d = frappe.new_doc("Server Script")
        d.name = ss_name
        d.update(payload)
        d.insert(ignore_permissions=True)
        out["script"] = "اتعمل"

    out["groups"] = assign_group_codes(out)

    frappe.db.commit()
    frappe.clear_cache()

    conf_path = os.path.join(SITES, "common_site_config.json")
    common_val = None
    try:
        with open(conf_path, encoding="utf-8") as h:
            common_val = (json.load(h) or {}).get("server_script_enabled")
    except Exception:
        common_val = None
    ss = frappe.db.get_value("Server Script", ss_name,
                             ["script_type", "doctype_event", "reference_doctype", "disabled"], as_dict=True)

    print("الحقول: اتعمل %d — كان موجود %d" % (len(out["fields_created"]), len(out["fields_existing"])))
    print("Server Script «%s»: %s" % (ss_name, out["script"]))
    if out["coded"]:
        print("فئات خدت كود دلوقتي: " + ", ".join("%s=%s" % (n, c) for n, c in out["coded"]))
    if out["kept"]:
        print("فئات كان ليها كود — زي ما هو: " + ", ".join("%s=%s" % (n, c) for n, c in out["kept"]))

    print("")
    print("جدول الفئات وأكوادها:")
    print("  الكود | الفئة | الأب")
    for g in out["groups"]:
        print("  [%s] %s  ←  %s   (%s)" % (g["code"], g["name"], g["parent"], g["note"]))
    left = [r["name"] for r in frappe.get_all("Item Group",
            filters={"custom_item_group_code": ["in", ["", None]]}, fields=["name"])
            if r["name"] != ROOT_GROUP]
    if left:
        print("  فئات لسه من غير كود (هيورّثوا كود الأب): " + ", ".join(left[:20]))

    problems = []
    if str(common_val) not in ("1", "True", "true"):
        problems.append("server_script_enabled مش متقرأ من common_site_config")
    if not ss:
        problems.append("Server Script مش موجود")
    else:
        if int(ss.get("disabled") or 0) != 0:
            problems.append("Server Script متوقف (disabled)")
        if ss.get("doctype_event") != "Before Insert" or ss.get("reference_doctype") != "Item":
            problems.append("Server Script مربوطش بـItem / Before Insert")
    for name in ("Item Group-custom_item_group_code", "Stock Settings-custom_item_code_mode"):
        if not frappe.db.exists("Custom Field", name):
            problems.append("حقل ناقص: " + name)
    if not frappe.get_all("Item Group", filters={"custom_item_group_code": ["!=", ""]}, limit=1):
        problems.append("مفيش أي فئة ليها كود — الأصناف مش هتاخد كود")

    print("")
    print("الفحص: server_script_enabled = %r | Server Script موجود ومفعّل = %s" %
          (common_val, bool(ss) and int(ss.get("disabled") or 0) == 0))
    if problems:
        print("✖ التكويد الهرمي مش مكتمل: " + " | ".join(problems))
        frappe.destroy()
        return 1
    print("✔ التكويد الهرمي جاهز — أي صنف جديد هيتكوّد لوحده (كود المجموعة الأم + كود المجموعة + 4 أرقام)")
    print("✔ مفيش أي صنف اتلمس ومفيش أي استيراد — ده إعداد بس")
    frappe.destroy()
    return 0


sys.exit(main())
PYEOF

cd "$BENCH_DIR" || exit 1
IC_SITE="$SITE" IC_SITES="$BENCH_DIR/sites" "$PYBIN" "$TMP/item_codes.py"
RC=$?

echo
if [ $RC -eq 0 ]; then
    echo "== النتيجة: تمام =="
    echo "الخطوة مكرّرة بأمان — تقدر تشغّلها تاني في أي وقت."
    exit 0
fi
echo "== النتيجة: فيه مشكلة =="
echo "ابعتلي المخرجات اللي فوق وأنا أصلّحها."
exit 1
