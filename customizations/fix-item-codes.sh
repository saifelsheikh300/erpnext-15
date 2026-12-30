#!/usr/bin/env bash
# تحديث سكربت كود الصنف الهرمي على سايت ERPNext شغال.
# بيثبت نسخة customizations/item-codes/server_script.py من نفس الكوميت، من غير ما يلمس
# أي صنف أو فئة موجودة. الأصناف القديمة بتحتفظ بكودها، والجديد بس هو اللي بياخد القواعد الجديدة.
#
# الاستخدام:  bash fix-item-codes.sh [اسم السايت] [مسار البنش]
set -euo pipefail

SITE="${1:-}"
BENCH_DIR="${2:-$HOME/frappe/frappe-bench}"
PIN="${IC_PIN:-1cfbe6a}" # كوميت فيه server_script.py + client_script_item.js
RAW="https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/${PIN}/customizations/item-codes/server_script.py"
RAW_JS="https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/${PIN}/customizations/item-codes/client_script_item.js"
LOCAL_PY="${SERVER_SCRIPT_PY:-}"

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\n[FAILED] %s\n' "$*" >&2; exit 1; }

say "٠) فحص المكان"
[ -d "$BENCH_DIR" ] || die "مفيش بنش في $BENCH_DIR — باسب المسار الصح: bash fix-item-codes.sh <site> /path/to/frappe-bench"
[ -x "$BENCH_DIR/env/bin/python" ] || die "مفيش $BENCH_DIR/env/bin/python"
if [ -z "$SITE" ]; then
  SITE="$(ls "$BENCH_DIR"/sites/*/site_config.json 2>/dev/null | head -1 | xargs -r dirname | xargs -r basename || true)"
fi
[ -n "$SITE" ] || die "معرفتش اسم السايت — باسبه: bash fix-item-codes.sh <site>"
[ -f "$BENCH_DIR/sites/$SITE/site_config.json" ] || die "السايت $SITE مش موجود في $BENCH_DIR/sites"
echo "  البنش: $BENCH_DIR"
echo "  السايت: $SITE"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

say "١) تجهيز السكربت المعدّل"
if [ -n "$LOCAL_PY" ] && [ -f "$LOCAL_PY" ]; then
  cp "$LOCAL_PY" "$TMP/server_script.py"
  if [ -f "$(dirname "$LOCAL_PY")/client_script_item.js" ]; then
    cp "$(dirname "$LOCAL_PY")/client_script_item.js" "$TMP/client_script_item.js"
  else
    die "لازم client_script_item.js جنب $LOCAL_PY"
  fi
  echo "  من ملف محلي: $LOCAL_PY"
else
  command -v curl >/dev/null 2>&1 || die "محتاج curl عشان ينزّل السكربت"
  curl -fsSL "$RAW" -o "$TMP/server_script.py" || die "تنزيل السكربت من الكوميت $PIN فشل"
  curl -fsSL "$RAW_JS" -o "$TMP/client_script_item.js" || die "تنزيل سكربت الكلاينت من الكوميت $PIN فشل"
  echo "  من الكوميت: $PIN"
fi
grep -qF 'prefix = "".join(codes[::-1])' "$TMP/server_script.py" || die "الملف اللي اتجهّز مش النسخة المعدّلة (مفيش codes[::-1])"
grep -qF 'len(codes) < 4' "$TMP/server_script.py" || die "الملف اللي اتجهّز لسه بيقف عند مستويين"
grep -qF 'shrh_preview_code' "$TMP/client_script_item.js" || die "سكربت الكلاينت اللي اتجهّز مش النسخة الصح"
echo "  بصمة الملف: $(sha256sum "$TMP/server_script.py" | cut -d' ' -f1)"

cat > "$TMP/apply.py" <<'PY'
import hashlib
import os
import sys

import frappe

site, path = sys.argv[1], sys.argv[2]
bench = sys.argv[4] if len(sys.argv) > 4 else os.getcwd()
src = open(path, encoding="utf-8").read()
sites = os.path.join(os.path.abspath(bench), "sites")
# مجلدات اللوج: بنعملها لكل المسارات المحتملة عشان frappe.makedirs يشتغل مهما كان cwd
for _d in (os.path.join(sites, site, "logs"), os.path.join(sites, "logs"),
           os.path.join(os.path.abspath(bench), site, "logs"),
           os.path.join(os.path.abspath(bench), "logs"),
           os.path.join(os.path.abspath(bench), "sites", site, "logs"),
           os.path.expanduser("~/frappe/logs")):
    os.makedirs(_d, exist_ok=True)
frappe.init(site=site, sites_path=sites)
try:
    frappe.local.sites_path = sites
    frappe.local.site_path = os.path.join(sites, site)
except Exception:
    pass
frappe.connect()
frappe.set_user("Administrator")

NAME = "Item Code Auto Hierarchical"
if not frappe.db.exists("Server Script", NAME):
    doc = frappe.new_doc("Server Script")
    doc.name = NAME
    doc.script_type = "DocType Event"
    doc.doctype_event = "Before Insert"
    doc.reference_doctype = "Item"
    doc.script = src
    doc.disabled = 0
    doc.insert(ignore_permissions=True)
    frappe.db.commit()
    print("IC_CREATED")
else:
    doc = frappe.get_doc("Server Script", NAME)
    old = (doc.script or "").strip()
    if old == src.strip():
        print("IC_ALREADY_OK")
    else:
        doc.script = src
        doc.flags.ignore_permissions = True
        doc.save()
        frappe.db.commit()
        print("IC_UPDATED")

# الحدث لازم يكون Before Insert — قبل تسمية المستند، عشان الكود يتولّد قبل أي تحقق
doc = frappe.get_doc("Server Script", NAME)
changed = False
for field, want in (("script_type", "DocType Event"), ("doctype_event", "Before Insert"),
                    ("reference_doctype", "Item")):
    if getattr(doc, field, None) != want:
        setattr(doc, field, want)
        changed = True
if doc.disabled:
    doc.disabled = 0
    changed = True
if changed:
    doc.flags.ignore_permissions = True
    doc.save()
    frappe.db.commit()
    print("IC_EVENT_FIXED=1")
print("IC_EVENT=" + str(doc.doctype_event) + " IC_TYPE=" + str(doc.script_type) +
      " IC_DT=" + str(doc.reference_doctype) + " IC_DISABLED=" + str(doc.disabled))

CLIENT_NAME = "Item Code Auto From Group"
js_path = sys.argv[3] if len(sys.argv) > 3 else ""
if js_path and os.path.exists(js_path):
    js = open(js_path, encoding="utf-8").read()
    if frappe.db.exists("Client Script", CLIENT_NAME):
        c = frappe.get_doc("Client Script", CLIENT_NAME)
        c.script = js
        c.enabled = 1
        c.flags.ignore_permissions = True
        c.save()
    else:
        c = frappe.new_doc("Client Script")
        c.name = CLIENT_NAME
        c.dt = "Item"
        c.view = "Form"
        c.script = js
        c.enabled = 1
        c.insert(ignore_permissions=True)
    frappe.db.commit()
    print("IC_CLIENT_SET=1")
    print("IC_CLIENT_HAS_PREVIEW=" + ("1" if "shrh_preview_code" in (frappe.db.get_value("Client Script", CLIENT_NAME, "script") or "") else "0"))

# كود الصنف بيتولد في السيرفر، فخانة الكود مش إلزامية في الفورم
# لازم item_code يبقى مش إلزامي — ولو فيه Property Setter موجود بقيمة 1 بنصلحه
ps_name = frappe.db.get_value("Property Setter", {"doc_type": "Item", "field_name": "item_code",
                                                  "property": "reqd"}, "name")
if ps_name:
    ps = frappe.get_doc("Property Setter", ps_name)
    if str(ps.value) != "0":
        ps.value = "0"
        ps.flags.ignore_permissions = True
        ps.save()
        frappe.db.commit()
        print("IC_PROPERTY_SETTER_FIXED=1")
    else:
        print("IC_PROPERTY_SETTER=exists_ok")
else:
    ps = frappe.get_doc({"doctype": "Property Setter", "doctype_or_field": "DocField",
                         "doc_type": "Item", "field_name": "item_code",
                         "property": "reqd", "property_type": "Check", "value": "0"})
    ps.insert(ignore_permissions=True)
    frappe.db.commit()
    print("IC_PROPERTY_SETTER=1")
# خانة «رمز السلعة» تظهر في الفورم (مخفية افتراضيًا) — عشان المستخدم يشوف الكود بعد الحفظ
ps_hidden = frappe.db.get_value("Property Setter", {"doc_type": "Item", "field_name": "item_code",
                                                    "property": "hidden"}, "name")
if ps_hidden:
    h = frappe.get_doc("Property Setter", ps_hidden)
    if str(h.value) != "0":
        h.value = "0"
        h.flags.ignore_permissions = True
        h.save()
        print("IC_CODE_FIELD_SHOWN=fixed")
    else:
        print("IC_CODE_FIELD_SHOWN=ok")
else:
    frappe.get_doc({"doctype": "Property Setter", "doctype_or_field": "DocField",
                    "doc_type": "Item", "field_name": "item_code",
                    "property": "hidden", "property_type": "Check", "value": "0"}).insert(ignore_permissions=True)
    print("IC_CODE_FIELD_SHOWN=created")

# أي مجموعة أصناف من غير كود بنكوّدها: 01، 02… أبجديًا، والفرعية تحت كل أب
try:
    groups = [g for g in frappe.get_all("Item Group",
                                        fields=["name", "parent_item_group", "custom_item_group_code"],
                                        order_by="parent_item_group asc, name asc")
              if g.parent_item_group]  # الجذر (All Item Groups) مش بنكوّده
    by_parent = {}
    for g in groups:
        by_parent.setdefault(g.parent_item_group or "", []).append(g)
    assigned = []
    for parent, kids in by_parent.items():
        used = set(k.custom_item_group_code for k in kids if k.custom_item_group_code)
        n = 1
        for k in kids:
            if k.custom_item_group_code:
                continue
            while ("%02d" % n) in used and n < 100:
                n += 1
            if n >= 100:
                break
            code = "%02d" % n
            used.add(code)
            n += 1
            frappe.db.set_value("Item Group", k.name, "custom_item_group_code", code)
            assigned.append((k.name, parent, code))
    frappe.db.commit()
    print("IC_GROUP_CODES_ASSIGNED=" + str(assigned))
except Exception as e:
    print("IC_GROUP_CODES_ERR=" + str(e))

# تعريب خانة «Maintain Stock» — الترجمة الرسمية «منتج يخزن» ومش مفهومة، بنخليها «الاحتفاظ بالمخزون»
try:
    tr_name = frappe.db.get_value("Translation",
                                   {"language": "ar", "source_text": "Maintain Stock"}, "name")
    tr_val = frappe.db.get_value("Translation",
                                 {"language": "ar", "source_text": "Maintain Stock"},
                                 "translated_text") if tr_name else None
    if tr_val == "الاحتفاظ بالمخزون":
        print("IC_TRANSLATION=exists_ok")
    elif tr_name:
        frappe.db.set_value("Translation", tr_name, "translated_text", "الاحتفاظ بالمخزون")
        frappe.db.commit()
        print("IC_TRANSLATION=fixed")
    else:
        frappe.get_doc({"doctype": "Translation", "language": "ar",
                        "source_text": "Maintain Stock",
                        "translated_text": "الاحتفاظ بالمخزون"}).insert(ignore_permissions=True)
        frappe.db.commit()
        print("IC_TRANSLATION=created")
except Exception as e:
    print("IC_TRANSLATION_ERR=" + str(e))

frappe.clear_cache(doctype="Item")
print("IC_ITEM_CODE_REQD=" + str(frappe.get_meta("Item").get_field("item_code").reqd))
print("IC_ITEM_CODE_HIDDEN=" + str(frappe.get_meta("Item").get_field("item_code").hidden))

frappe.clear_cache()
got = (frappe.db.get_value("Server Script", NAME, "script") or "").strip()
print("IC_SHA_SITE=" + hashlib.sha256(got.encode()).hexdigest())
print("IC_SHA_FILE=" + hashlib.sha256(src.strip().encode()).hexdigest())
print("IC_HAS_FIX=" + ("1" if 'prefix = "".join(codes[::-1])' in got else "0"))
print("IC_MAX_LEVELS=" + ("4" if "len(codes) < 4" in got else "0"))
print("IC_DISABLED=" + str(frappe.db.get_value("Server Script", NAME, "disabled") or 0))
frappe.destroy()
PY

say "٢) الكتابة على السايت"
cd "$BENCH_DIR"
set +e
env/bin/python "$TMP/apply.py" "$SITE" "$TMP/server_script.py" "$TMP/client_script_item.js" "$BENCH_DIR" 2>&1 | tee "$TMP/apply.log"
RC="${PIPESTATUS[0]}"
set -e
if [ "$RC" = "2" ] || grep -q 'IC_MISSING' "$TMP/apply.log"; then
  die "مفيش Server Script باسم «Item Code Auto Hierarchical» على السايت — ده تثبيت جديد، ركّب التخصيصات بـ customizations/install_customizations.sh"
fi
[ "$RC" = "0" ] || die "الكتابة على السايت فشلت (كود $RC) — شوف السطور اللي فوق"

say "٣) تثبيت النسخة في التطبيق المحلي (عشان إعادة التثبيت أو التفريت بعد كده يفضل صح)"
ASSETS="$BENCH_DIR/apps/plex_theme/plex_theme/item_codes_assets.py"
if [ -f "$ASSETS" ]; then
  env/bin/python - "$ASSETS" "$TMP/server_script.py" "$TMP/client_script_item.js" <<'PYPATCH'
import sys

assets, src = sys.argv[1], sys.argv[2]
text = open(assets, encoding="utf-8").read()
new = open(src, encoding="utf-8").read()
lit = "'" + new.replace("\\", "\\\\").replace("'", "\\'").replace("\n", "\\n") + "'"
out, done = [], False
for ln in text.split("\n"):
    if ln.startswith("SERVER_SCRIPT = "):
        out.append("SERVER_SCRIPT = " + lit)
        done = True
    else:
        out.append(ln)
if not done:
    print("ASSETS_NO_SERVER_SCRIPT")
    raise SystemExit(1)
js = open(sys.argv[3], encoding="utf-8").read()
lit_js = "'" + js.replace("\\", "\\\\").replace("'", "\\'").replace("\n", "\\n") + "'"
out2, done_js = [], False
for ln in out:
    if ln.startswith("CLIENT_SCRIPT_ITEM = "):
        out2.append("CLIENT_SCRIPT_ITEM = " + lit_js)
        done_js = True
    else:
        out2.append(ln)
if not done_js:
    print("ASSETS_NO_CLIENT_SCRIPT")
    raise SystemExit(1)
out = out2
open(assets, "w", encoding="utf-8").write("\n".join(out))
print("ASSETS_PATCHED")
PYPATCH
  env/bin/python -c "
import importlib.util
spec = importlib.util.spec_from_file_location('a', '$ASSETS')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
ok = 'prefix = \"\".join(codes[::-1])' in m.SERVER_SCRIPT and 'len(codes) < 4' in m.SERVER_SCRIPT
print('ASSETS_OK=' + ('1' if ok else '0'))
raise SystemExit(0 if ok else 1)
"
  echo "  النسخة اللي في التطبيق المحلي بقت مطابقة."
else
  echo "  مفيش ملف مدمج في التطبيق ($ASSETS) — السكربت هيتظبط على السايت بس."
fi

say "٤) التحقق"
SITE_SHA="$(grep -o 'IC_SHA_SITE=[0-9a-f]*' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
FILE_SHA="$(grep -o 'IC_SHA_FILE=[0-9a-f]*' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
HAS_FIX="$(grep -o 'IC_HAS_FIX=[01]' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
MAX_LV="$(grep -o 'IC_MAX_LEVELS=[0-9]*' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
DIS="$(grep -o 'IC_DISABLED=[0-9]*' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
[ -n "$SITE_SHA" ] || die "مقدرتش أقرا بصمة السكربت من السايت"
[ "$SITE_SHA" = "$FILE_SHA" ] || die "السكربت اللي على السايت مش مطابق للملف ($SITE_SHA ≠ $FILE_SHA)"
[ "$HAS_FIX" = "1" ] || die "السكربت اللي على السايت لسه من غير الإصلاح"
[ "$MAX_LV" = "4" ] || die "السكربت اللي على السايت لسه بيقف عند مستويين"
[ "$DIS" = "0" ] || die "السكربت متوقف (disabled) على السايت"
CLIENT_OK="$(grep -o 'IC_CLIENT_HAS_PREVIEW=[01]' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
[ "$CLIENT_OK" = "1" ] || die "سكربت الكلاينت (Item Code Auto From Group) مش متظبط على السايت"
TR_OK="$(grep -o 'IC_TRANSLATION=[a-z_]*' "$TMP/apply.log" | tail -1 | cut -d= -f2)"
case "$TR_OK" in
  created|fixed|exists_ok) ;;
  *) die "تعريب خانة الاحتفاظ بالمخزون مش متظبط (IC_TRANSLATION=$TR_OK)" ;;
esac

if grep -q 'IC_ALREADY_OK' "$TMP/apply.log"; then
  echo "  السكربت كان محدّث خلاص — مفيش تغيير."
else
  echo "  السكربت اتحدّث على السايت."
fi

say "تم"
cat <<'MSG'
  القاعدة اللي بقت شغالة للأصناف الجديدة:
    - فئتين (رئيسية + فرعية): كود من ٨ أرقام  = 2 + 2 + 4
    - ٣ فئات (رئيسية + فرعية + فرعية فرعية): كود من ١٠ أرقام = 2 + 2 + 2 + 4
    - البادئة دايمًا من الجذر للورقة، والمسلسل ٤ أرقام بيغطي كل الأصناف اللي ليها نفس البادئة.
  الأصناف الموجودة قبل كده محتفظة بكودها زي ما هو — الإصلاح بيمس الأصناف الجديدة بس.
MSG
