#!/usr/bin/env bash
# ترتيب فورم الصنف على سايت ERPNext شغال: حقول ERPNext الأصلية فوق،
# وخانات التطبيقات (ETA / إيزي أوردرز / أي Custom Field على Item) في قسم واحد
# اسمه «إيزي أوردرز و ETA» في آخر الفورم، مقفول افتراضيًا.
#
# الاستخدام:  bash fix-item-form-layout.sh [اسم السايت] [مسار البنش]
set -euo pipefail

SITE="${1:-}"
BENCH_DIR="${2:-$HOME/frappe/frappe-bench}"

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\n[FAILED] %s\n' "$*" >&2; exit 1; }

say "٠) فحص المكان"
[ -d "$BENCH_DIR" ] || die "مفيش بنش في $BENCH_DIR — باسب المسار الصح: bash fix-item-form-layout.sh <site> /path/to/frappe-bench"
[ -x "$BENCH_DIR/env/bin/python" ] || die "مفيش $BENCH_DIR/env/bin/python"
if [ -z "$SITE" ]; then
  SITE="$(ls "$BENCH_DIR"/sites/*/site_config.json 2>/dev/null | head -1 | xargs -r dirname | xargs -r basename || true)"
fi
[ -n "$SITE" ] || die "معرفتش اسم السايت — باسبه: bash fix-item-form-layout.sh <site>"
[ -f "$BENCH_DIR/sites/$SITE/site_config.json" ] || die "السايت $SITE مش موجود في $BENCH_DIR/sites"
echo "  البنش: $BENCH_DIR"
echo "  السايت: $SITE"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

say "١) ترتيب الفورم"
cat > "$TMP/layout.py" <<'PY'
import os
import sys

import frappe

site, bench = sys.argv[1], sys.argv[2]
sites = os.path.join(bench, "sites")
for d in (os.path.join(sites, site, "logs"), os.path.join(sites, "logs"),
          os.path.join(bench, "logs"), os.path.expanduser("~/frappe/logs")):
    os.makedirs(d, exist_ok=True)

frappe.init(site=site, sites_path=sites)
try:
    frappe.local.sites_path = sites
    frappe.local.site_path = os.path.join(sites, site)
except Exception:
    pass
frappe.connect()
frappe.set_user("Administrator")

DT = "Item"
SECTION_FIELD = "custom_eo_eta_section"
SECTION_LABEL = "إيزي أوردرز و ETA"
TOP = ["item_code", "item_name", "item_group", "stock_uom"]
SKIP_BREAKS = ("Section Break", "Column Break", "Tab Break")


def fail(msg):
    print("IFL_ERR=" + msg)
    raise SystemExit(3)


# ---------- ١) خانات التطبيقات على Item ----------
base = set(frappe.get_all("DocField", filters={"parent": DT}, pluck="fieldname"))
customs = frappe.get_all(
    "Custom Field",
    filters={"dt": DT},
    fields=["name", "fieldname", "label", "fieldtype", "insert_after", "module", "idx"],
    order_by="idx asc, creation asc",
)
print("IFL_BASE_FIELDS=" + str(len(base)))
print("IFL_CUSTOM_FIELDS=" + str(len(customs)))

app_fields = [c for c in customs
              if c.fieldname not in base
              and c.fieldtype not in SKIP_BREAKS
              and c.fieldname != SECTION_FIELD]
print("IFL_APP_FIELDS=" + ",".join(c.fieldname for c in app_fields) or "IFL_APP_FIELDS=")

# ---------- ٢) القسم الجديد في آخر الفورم ----------
meta = frappe.get_meta(DT)
order = [df.fieldname for df in meta.fields if df.fieldname]
last_field = None
for fn in reversed(order):
    if fn == SECTION_FIELD:
        continue
    last_field = fn
    break
if not last_field:
    fail("معرفتش آخر حقل في الفورم")
print("IFL_LAST_FIELD=" + last_field)

sec = frappe.db.get_value("Custom Field", {"dt": DT, "fieldname": SECTION_FIELD})
if sec:
    doc = frappe.get_doc("Custom Field", sec)
    changed = False
    if doc.label != SECTION_LABEL:
        doc.label = SECTION_LABEL
        changed = True
    if not doc.collapsible:
        doc.collapsible = 1
        changed = True
    if doc.insert_after != last_field:
        doc.insert_after = last_field
        changed = True
    if changed:
        doc.save(ignore_permissions=True)
        print("IFL_SECTION=updated")
    else:
        print("IFL_SECTION=exists_ok")
else:
    frappe.get_doc({
        "doctype": "Custom Field",
        "dt": DT,
        "fieldname": SECTION_FIELD,
        "label": SECTION_LABEL,
        "fieldtype": "Section Break",
        "insert_after": last_field,
        "collapsible": 1,
    }).insert(ignore_permissions=True)
    print("IFL_SECTION=created")

# ---------- ٣) نقل خانات التطبيقات جوه القسم ----------
moved = []
prev = SECTION_FIELD
for c in app_fields:
    cf = frappe.get_doc("Custom Field", c.name)
    if cf.insert_after != prev:
        cf.insert_after = prev
        cf.save(ignore_permissions=True)
    moved.append(cf.fieldname)
    prev = cf.fieldname
frappe.db.commit()
print("IFL_MOVED_COUNT=" + str(len(moved)))
print("IFL_MOVED=" + ",".join(moved))

# ---------- ٤) التحقق ----------
frappe.clear_cache(doctype=DT)
meta = frappe.get_meta(DT)
# naming_series مش بيظهر في الفورم لما يبقى فيه سلسلة تسمية واحدة، وأي حقل ليه
# depends_on بيظهر بشروطه — فبنستثنيهم من فحص «أول ٤ حقول».
IGNORE = {"naming_series"}
visible = [df.fieldname for df in meta.fields
           if df.fieldname and not df.hidden and df.fieldtype not in SKIP_BREAKS
           and df.fieldname not in IGNORE and not df.get("depends_on")]
print("IFL_TOP6=" + ",".join(visible[:6]))
print("IFL_FIRST4=" + ",".join(visible[:4]))
print("IFL_FIRST4_OK=" + ("1" if visible[:4] == TOP else "0"))

pos = {fn: i for i, fn in enumerate([df.fieldname for df in meta.fields if df.fieldname])}
sec_pos = pos.get(SECTION_FIELD, -1)
above = [f for f in moved if 0 <= pos.get(f, 10 ** 6) < sec_pos]
print("IFL_ABOVE_SECTION=" + (",".join(above) if above else ""))
print("IFL_SECTION_POS=" + str(sec_pos) + " IFL_TOTAL_FIELDS=" + str(len(pos)))

sec_doc = frappe.get_doc("Custom Field", frappe.db.get_value("Custom Field", {"dt": DT, "fieldname": SECTION_FIELD}))
print("IFL_SECTION_LABEL=" + (sec_doc.label or ""))
print("IFL_SECTION_COLLAPSIBLE=" + str(sec_doc.collapsible or 0))
print("IFL_SECTION_AFTER=" + (sec_doc.insert_after or ""))

if sec_pos < 0:
    fail("القسم مش موجود في الميتا بعد الترتيب")
if above:
    fail("فيه خانات تطبيقات لسه فوق القسم: " + ",".join(above))
if visible[:4] != TOP:
    fail("أول ٤ حقول مش زي المطلوب: " + ",".join(visible[:4]))

print("IFL_OK=1")
frappe.db.commit()
frappe.destroy()
PY

cd "$BENCH_DIR"
set +e
env/bin/python "$TMP/layout.py" "$SITE" "$BENCH_DIR" 2>&1 | tee "$TMP/layout.log"
RC="${PIPESTATUS[0]}"
set -e
[ "$RC" = "0" ] || die "ترتيب الفورم فشل (كود $RC) — شوف السطور اللي فوق"

say "٢) التحقق النهائي"
TOP6="$(grep -o 'IFL_TOP6=.*' "$TMP/layout.log" | tail -1 | cut -d= -f2)"
MOVED="$(grep -o 'IFL_MOVED_COUNT=[0-9]*' "$TMP/layout.log" | tail -1 | cut -d= -f2)"
COLL="$(grep -o 'IFL_SECTION_COLLAPSIBLE=[0-9]*' "$TMP/layout.log" | tail -1 | cut -d= -f2)"
LABEL="$(grep -o 'IFL_SECTION_LABEL=.*' "$TMP/layout.log" | tail -1 | cut -d= -f2)"
grep -q 'IFL_OK=1' "$TMP/layout.log" || die "الترتيب ما تأكدش (IFL_OK مش موجود)"
[ "$COLL" = "1" ] || die "القسم مش مقفول افتراضيًا (collapsible=$COLL)"

say "تم"
cat <<MSG
  أول ٦ حقول ظاهرة: $TOP6
  عدد الخانات اللي اتنقلت: $MOVED
  القسم: «$LABEL» — مقفول افتراضيًا (collapsible=$COLL)
MSG
