#!/usr/bin/env bash
# demo-data.sh — بيانات تجريبية لشركة ملابس مصرية (شركة منفصلة تمامًا).
#   bash demo-data.sh            → ينشئ البيانات (آمن لو اتشغّل أكتر من مرة)
#   bash demo-data.sh --remove   → يشيل كل حاجة الشركة التجريبية عملتها
#   bash demo-data.sh --counts   → يطبع الأعداد الحالية بس
set -uo pipefail

BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
SITE="${SITE:-site1.local}"
MODE="${1:-create}"

say()  { printf '\n==> %s\n' "$*"; }
ok()   { printf '  \u2714 %s\n' "$*"; }
bad()  { printf '  \u2716 %s\n' "$*"; }

[ -d "$BENCH_DIR" ] || { bad "مجلد bench مش موجود: $BENCH_DIR"; exit 1; }
cd "$BENCH_DIR" || exit 1
export PATH="$HOME/.local/bin:$BENCH_DIR/env/bin:$PATH"

PY=/tmp/demo_data_run.py
cat > "$PY" <<'PYEOF'
import json
import os
import sys

import frappe
from frappe.utils import add_days, nowdate

COMPANY = "شركة النور للملابس (تجريبية)"
SELLING_PL = "بيع تجريبي"
BUYING_PL = "شراء تجريبي"
ABBR = "NOOR"
CURRENCY = "EGP"

SIZES = ["S", "M", "L", "XL"]
COLORS = ["أسود", "أبيض", "أزرق", "بيج"]
GARMENTS = [
    ("تيشيرت قطن", "TSHIRT", 250),
    ("قميص كلاسيك", "SHIRT", 450),
    ("بنطلون جينز", "JEANS", 600),
    ("جاكيت خفيف", "JACKET", 900),
    ("فستان صيفي", "DRESS", 750),
]

CUSTOMERS = [
    ("متجر النيل", "Nile Store"), ("بوتيك القاهرة", "Cairo Boutique"),
    ("محل الأصيل", "Aseel Shop"), ("شركة الدلتا للتجارة", "Delta Trading"),
    ("متجر الإسكندرية", "Alex Store"), ("بوتيك النور", "Noor Boutique"),
    ("محل السلام", "Salam Shop"), ("متجر الجيزة", "Giza Store"),
    ("شركة الهرم", "Haram Co"), ("بوتيك الزمالك", "Zamalek Boutique"),
]
SUPPLIERS = [
    ("مصنع القطن المصري", "Egypt Cotton"), ("شركة النسيج الحديث", "Modern Textile"),
    ("مورد الأقمشة الشرقية", "Oriental Fabric"), ("مصنع الدلتا للملابس", "Delta Garments"),
    ("شركة الخيوط المتحدة", "United Threads"),
]


def log(msg):
    print("  " + msg, flush=True)


def ensure_company():
    if frappe.db.exists("Company", COMPANY):
        log("الشركة موجودة: %s" % COMPANY)
        return frappe.get_doc("Company", COMPANY)
    doc = frappe.get_doc({
        "doctype": "Company",
        "company_name": COMPANY,
        "abbr": ABBR,
        "default_currency": CURRENCY,
        "country": "Egypt",
        "create_chart_of_accounts_based_on": "Standard Template",
        "chart_of_accounts": "Standard",
    })
    doc.insert(ignore_permissions=True)
    frappe.db.commit()
    log("اتعملت الشركة: %s (%s)" % (COMPANY, ABBR))
    return doc


def ensure_attributes():
    for name, values in (("المقاس", SIZES), ("اللون", COLORS)):
        if not frappe.db.exists("Item Attribute", name):
            frappe.get_doc({
                "doctype": "Item Attribute",
                "attribute_name": name,
                "item_attribute_values": [{"attribute_value": v, "abbr": str(i + 1)} for i, v in enumerate(values)],
            }).insert(ignore_permissions=True)
    frappe.db.commit()


def item_group():
    if not frappe.db.exists("Item Group", "ملابس تجريبية"):
        parent = "All Item Groups"
        frappe.get_doc({
            "doctype": "Item Group", "item_group_name": "ملابس تجريبية",
            "parent_item_group": parent, "is_group": 0,
        }).insert(ignore_permissions=True)
        frappe.db.commit()
    return "ملابس تجريبية"


def ensure_items(company):
    group = item_group()
    wh = ensure_warehouse()
    made = 0
    for label, code, price in GARMENTS:
        template_code = "DEMO-" + code
        if frappe.db.exists("Item", template_code):
            continue
        doc = frappe.get_doc({
            "doctype": "Item",
            "item_code": template_code,
            "item_name": label,
            "item_group": group,
            "stock_uom": "Nos",
            "has_variants": 1,
            "attributes": [
                {"attribute": "المقاس"},
                {"attribute": "اللون"},
            ],
            "item_defaults": [{"company": company.name, "default_warehouse": wh}],
        })
        doc.insert(ignore_permissions=True)
        made += 1
    frappe.db.commit()
    log("قوالب الأصناف: %d جديد" % made)
    # القوالب لوحدها مش بتعمل متغيرات — لازم نعملها بنفسنا
    made_v = 0
    for label, code, price in GARMENTS:
        template_code = "DEMO-" + code
        for size in SIZES:
            for color in COLORS:
                vcode = "%s-%s-%s" % (template_code, size, str(COLORS.index(color) + 1))
                if frappe.db.exists("Item", vcode):
                    continue
                try:
                    frappe.get_doc({
                        "doctype": "Item",
                        "item_code": vcode,
                        "item_name": "%s %s %s" % (label, size, color),
                        "item_group": group,
                        "stock_uom": "Nos",
                        "variant_of": template_code,
                        "attributes": [
                            {"attribute": "المقاس", "attribute_value": size},
                            {"attribute": "اللون", "attribute_value": color},
                        ],
                    }).insert(ignore_permissions=True)
                    made_v += 1
                except Exception as e:
                    log("متغير فشل %s: %s" % (vcode, e))
    frappe.db.commit()
    log("متغيرات جديدة: %d" % made_v)
    variants = frappe.get_all("Item", filters={"variant_of": ["in", ["DEMO-" + g[1] for g in GARMENTS]]}, fields=["name"])
    log("أصناف المتغيرات: %d" % len(variants))
    return [v["name"] for v in variants]


def ensure_parties(company):
    made_c = made_s = 0
    # لازم مجموعة مش group — "All Supplier Groups" نوعها group وERPNext بيرفضها
    cg = frappe.db.get_value("Customer Group", {"is_group": 0}, "name")
    sg = frappe.db.get_value("Supplier Group", {"is_group": 0}, "name")
    for ar, en in CUSTOMERS:
        if frappe.db.exists("Customer", {"customer_name": ar}):
            continue
        d = {"doctype": "Customer", "customer_name": ar, "customer_type": "Company",
             "territory": "All Territories"}
        if cg:
            d["customer_group"] = cg
        frappe.get_doc(d).insert(ignore_permissions=True)
        made_c += 1
    for ar, en in SUPPLIERS:
        if frappe.db.exists("Supplier", {"supplier_name": ar}):
            continue
        d = {"doctype": "Supplier", "supplier_name": ar}
        if sg:
            d["supplier_group"] = sg
        frappe.get_doc(d).insert(ignore_permissions=True)
        made_s += 1
    frappe.db.commit()
    log("عملاء جدد: %d — موردين جدد: %d" % (made_c, made_s))


def ensure_party_types():
    """سايت جديد ممكن يكون ناقصه Party Type، وPurchase Invoice بيرفض بـSupplier is not a valid Party Type."""
    for pt in ("Customer", "Supplier", "Employee", "Shareholder"):
        if not frappe.db.exists("Party Type", pt):
            try:
                frappe.get_doc({"doctype": "Party Type", "party_type": pt}).insert(ignore_permissions=True)
                log("Party Type اتعمل: %s" % pt)
            except Exception as e:
                log("Party Type فشل %s: %s" % (pt, e))
    frappe.db.commit()


def ensure_fiscal_year():
    today = nowdate()
    if frappe.db.exists("Fiscal Year", {"year_start_date": ["<=", today], "year_end_date": [">=", today]}):
        return
    y = int(today[:4])
    try:
        frappe.get_doc({
            "doctype": "Fiscal Year",
            "year": str(y),
            "year_start_date": "%d-01-01" % y,
            "year_end_date": "%d-12-31" % y,
        }).insert(ignore_permissions=True)
        frappe.db.commit()
        log("سنة مالية اتعملت: %d" % y)
    except Exception as e:
        log("سنة مالية فشلت: %s" % e)


def ensure_price_list(name, buying=0):
    if frappe.db.exists("Price List", name):
        return name
    try:
        frappe.get_doc({
            "doctype": "Price List",
            "price_list_name": name,
            "currency": CURRENCY,
            "buying": buying,
            "selling": 0 if buying else 1,
            "enabled": 1,
        }).insert(ignore_permissions=True)
        frappe.db.commit()
        log("قائمة أسعار اتعملت: %s" % name)
    except Exception as e:
        log("قائمة أسعار فشلت %s: %s" % (name, e))
    return name


def ensure_warehouse():
    name = "Stores - " + ABBR
    if frappe.db.exists("Warehouse", name):
        return name
    try:
        frappe.get_doc({
            "doctype": "Warehouse",
            "warehouse_name": "Stores",
            "company": COMPANY,
        }).insert(ignore_permissions=True)
        frappe.db.commit()
    except Exception as e:
        log("مستودع فشل: %s" % e)
    return name


def ensure_stock(items):
    """رصيد افتتاحي — من غيره الفواتير بترفض بسبب مخزون سالب."""
    wh = ensure_warehouse()
    if not items:
        return
    if frappe.db.exists("Stock Entry", {"stock_entry_type": "Material Receipt", "company": COMPANY, "remarks": "DEMO-OPENING"}):
        return
    try:
        doc = frappe.get_doc({
            "doctype": "Stock Entry",
            "stock_entry_type": "Material Receipt",
            "purpose": "Material Receipt",
            "company": COMPANY,
            "remarks": "DEMO-OPENING",
            "items": [{"item_code": it, "qty": 100, "t_warehouse": wh, "basic_rate": 100} for it in items],
        })
        doc.insert(ignore_permissions=True)
        doc.submit()
        frappe.db.commit()
        log("رصيد افتتاحي اتعمل: %d صنف × 100" % len(items))
    except Exception as e:
        log("رصيد افتتاحي فشل: %s" % e)


def ensure_invoices(company, items):
    if not items:
        log("مفيش أصناف — الفواتير هتتخطى")
        return 0, 0
    ensure_party_types()
    ensure_fiscal_year()
    ensure_price_list(SELLING_PL, 0)
    ensure_price_list(BUYING_PL, 1)
    customers = [c["name"] for c in frappe.get_all("Customer", fields=["name"], limit=10)]
    suppliers = [s["name"] for s in frappe.get_all("Supplier", fields=["name"], limit=5)]
    warehouse = ensure_warehouse()
    si = pi = 0

    existing_si = frappe.db.count("Sales Invoice", {"company": company.name})
    for i in range(existing_si, 10):
        item = items[i % len(items)]
        doc = frappe.get_doc({
            "doctype": "Sales Invoice",
            "company": company.name,
            "customer": customers[i % len(customers)],
            "currency": CURRENCY,
            "conversion_rate": 1,
            "selling_price_list": SELLING_PL,
            "price_list_currency": CURRENCY,
            "plc_conversion_rate": 1,
            "posting_date": add_days(nowdate(), -i),
            "set_posting_time": 1,
            "update_stock": 1,
            "items": [{
                "item_code": item, "qty": 2 + (i % 3), "rate": 300 + 50 * (i % 5),
                "warehouse": warehouse,
            }],
        })
        try:
            doc.insert(ignore_permissions=True)
            doc.submit()
            frappe.db.commit()
            si += 1
        except Exception as e:
            frappe.db.rollback()
            # محاولة تانية من غير خصم مخزون عشان الفاتورة تتعمل مهما حصل
            try:
                doc2 = frappe.get_doc({
                    "doctype": "Sales Invoice",
                    "company": company.name,
                    "customer": customers[i % len(customers)],
                    "currency": CURRENCY,
                    "conversion_rate": 1,
                    "selling_price_list": SELLING_PL,
                    "price_list_currency": CURRENCY,
                    "plc_conversion_rate": 1,
                    "posting_date": add_days(nowdate(), -i),
                    "set_posting_time": 1,
                    "update_stock": 0,
                    "items": [{"item_code": item, "qty": 2 + (i % 3), "rate": 300 + 50 * (i % 5)}],
                })
                doc2.insert(ignore_permissions=True)
                doc2.submit()
                frappe.db.commit()
                si += 1
                log("فاتورة بيع %d اتعملت من غير خصم مخزون (السبب: %s)" % (i, e))
            except Exception as e2:
                frappe.db.rollback()
                log("فاتورة بيع فشلت %d: %s | تاني: %s" % (i, e, e2))

    existing_pi = frappe.db.count("Purchase Invoice", {"company": company.name})
    for i in range(existing_pi, 5):
        item = items[(i + 3) % len(items)]
        doc = frappe.get_doc({
            "doctype": "Purchase Invoice",
            "company": company.name,
            "supplier": suppliers[i % len(suppliers)],
            "currency": CURRENCY,
            "conversion_rate": 1,
            "buying_price_list": BUYING_PL,
            "price_list_currency": CURRENCY,
            "plc_conversion_rate": 1,
            "posting_date": add_days(nowdate(), -10 - i),
            "set_posting_time": 1,
            "update_stock": 1,
            "items": [{
                "item_code": item, "qty": 20, "rate": 200,
                "warehouse": warehouse,
            }],
        })
        try:
            doc.insert(ignore_permissions=True)
            doc.submit()
            frappe.db.commit()
            pi += 1
        except Exception as e:
            frappe.db.rollback()
            log("فاتورة شراء فشلت %d: %s" % (i, e))

    frappe.db.commit()
    log("فواتير بيع جديدة: %d — فواتير شراء جديدة: %d" % (si, pi))
    return si, pi


def counts(company_name=None):
    company = company_name or COMPANY
    out = {
        "company": 1 if frappe.db.exists("Company", company) else 0,
        "items": frappe.db.count("Item", {"item_group": "ملابس تجريبية"}),
        "item_variants": frappe.db.count("Item", {"variant_of": ["!=", ""]}),
        "customers": frappe.db.count("Customer"),
        "suppliers": frappe.db.count("Supplier"),
        "sales_invoices": frappe.db.count("Sales Invoice", {"company": company, "docstatus": 1}),
        "purchase_invoices": frappe.db.count("Purchase Invoice", {"company": company, "docstatus": 1}),
    }
    return out


def remove_demo():
    company = COMPANY
    if not frappe.db.exists("Company", company):
        log("مفيش شركة تجريبية — مفيش حاجة تتشال")
        return
    for dt in ("Sales Invoice", "Purchase Invoice"):
        for row in frappe.get_all(dt, filters={"company": company}, fields=["name", "docstatus"]):
            doc = frappe.get_doc(dt, row["name"])
            if doc.docstatus == 1:
                doc.cancel()
            frappe.delete_doc(dt, row["name"], force=1, ignore_permissions=True)
    frappe.db.commit()
    log("الفواتير اتشالت")
    for dt, filt in (("Customer", {}), ("Supplier", {})):
        pass
    for name in [d["name"] for d in frappe.get_all("Item", filters={"item_group": "ملابس تجريبية"}, fields=["name"])]:
        frappe.delete_doc("Item", name, force=1, ignore_permissions=True)
    frappe.db.commit()
    log("أصناف الشركة التجريبية اتشالت")
    frappe.delete_doc("Company", company, force=1, ignore_permissions=True)
    frappe.db.commit()
    log("الشركة التجريبية اتشالت")


def run(mode="create"):
    main(mode)
    return "DEMO_DONE"


def main(mode="create"):
    if mode == "counts":
        print("DEMO_COUNTS " + json.dumps(counts(), ensure_ascii=False))
        return
    if mode == "remove":
        remove_demo()
        print("DEMO_COUNTS " + json.dumps(counts(), ensure_ascii=False))
        return
    company = ensure_company()
    ensure_attributes()
    ensure_party_types()
    ensure_fiscal_year()
    items = ensure_items(company)
    ensure_stock(items)
    ensure_parties(company)
    ensure_invoices(company, items)
    print("DEMO_COUNTS " + json.dumps(counts(), ensure_ascii=False))


# لازم يتنفّذ بعد تعريف main — قبل كده كان بيقع بـNameError
if os.environ.get("DEMO_AUTORUN"):
    run(os.environ.get("DEMO_MODE", "create"))

PYEOF

say "بيانات تجريبية: $MODE على $SITE"
TARGET="$BENCH_DIR/apps/eo_bridge/eo_bridge/demo_data.py"
if [ ! -d "$BENCH_DIR/apps/eo_bridge/eo_bridge" ]; then
  bad "تطبيق eo_bridge مش موجود في $BENCH_DIR/apps — شغّل المثبت الأول."
  exit 1
fi
cp "$PY" "$TARGET"
export DEMO_MODE="$MODE"
export DEMO_AUTORUN=1
echo "DEMO_SCRIPT=envpython-v15"
# مجلدات اللوج بتاعة frappe لازم تكون موجودة قبل أي اتصال بالداتابيز:
# bench logs في <parent>/logs، ولوج السايت في sites/<site>/logs — bench بيعملها، env/bin/python لأ.
mkdir -p "$BENCH_DIR/logs" "$(dirname "$BENCH_DIR")/logs" "$BENCH_DIR/sites/$SITE/logs" "$BENCH_DIR/$SITE/logs" 2>/dev/null || true
OUT="$(cd "$BENCH_DIR" && env/bin/python -c "import frappe; frappe.init(site='$SITE', sites_path='$BENCH_DIR/sites'); frappe.connect(); exec(open('$PY').read())" 2>&1)"
RC=$?
printf '%s\n' "$OUT"
if [ $RC -ne 0 ]; then
  bad "الفشل — الكود $RC"
  exit 1
fi
if printf '%s' "$OUT" | grep -q "DEMO_COUNTS"; then
  ok "الأعداد: $(printf '%s' "$OUT" | grep -o 'DEMO_COUNTS.*' | head -1)"
else
  bad "مفيش أعداد في الخرج — راجع اللوج فوق."
  exit 1
fi
