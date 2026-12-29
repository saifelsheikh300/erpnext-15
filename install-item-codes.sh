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

# الفئات الرئيسية: بنعطيها الأكواد أبجديًا (01..05) — والفرعية بتورّث كود الأب،
# فمش بنلمسها. أي كود موجود على الموقع مش بيتغيّر أبدًا.
MAIN_GROUPS = ["Consumables", "Products", "Raw Material", "Services", "Sub Assemblies"]
MAIN_GROUPS_AR = {"Consumables": "مستهلك", "Products": "المنتجات", "Raw Material": "المواد الخام",
                  "Services": "الخدمات", "Sub Assemblies": "المجمعات الفرعية"}
ROOT_GROUP = "All Item Groups"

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


def main():
    frappe.init(site=SITE, sites_path=SITES)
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

    for i, en in enumerate(sorted(MAIN_GROUPS), start=1):
        code = str(i).zfill(2)
        ar = MAIN_GROUPS_AR.get(en)
        name = None
        for cand in (ar, en):
            if cand and frappe.db.exists("Item Group", cand):
                name = cand
                break
        if not name:
            continue
        have = frappe.db.get_value("Item Group", name, "custom_item_group_code")
        if have:
            out["kept"].append((name, have))
        else:
            frappe.db.set_value("Item Group", name, "custom_item_group_code", code)
            out["coded"].append((name, code))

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
    rows = frappe.get_all("Item Group", fields=["name", "parent_item_group", "custom_item_group_code"],
                          order_by="lft asc, name asc")
    for r in rows:
        if r["name"] == ROOT_GROUP:
            continue
        code = r["custom_item_group_code"] or ""
        note = ""
        if not code:
            p = r["parent_item_group"]
            pcode = frappe.db.get_value("Item Group", p, "custom_item_group_code") if p else None
            note = ("   ← بيورّث كود الأب " + str(pcode)) if pcode else "   ← من غير كود (مش هياخد كود لوحده)"
        print("  [%s] %s%s" % (code or " -", r["name"], note))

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
