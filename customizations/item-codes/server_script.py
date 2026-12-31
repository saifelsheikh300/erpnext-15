# نسخة معدّلة من customizations/item-codes/server_script.py
# الفرق الوحيد: بتقرا سلسلة الأجداد كلها (مش مستويين بس)، فالكود بيبقى
#   الرئيسية(2) + الفرعية(2) + الفرعية الفرعية(2) + مسلسل(4)
# مثال 3 مستويات: 0801010001
# ملاحظة: reversed() مش متاحة جوه sandbox الـServer Script، فبنستخدم codes[::-1]
if not doc.item_code:
    mode = frappe.db.get_single_value("Stock Settings", "custom_item_code_mode") or "Hierarchical"
    if mode == "Plain":
        row = frappe.db.sql("select max(cast(item_code as unsigned)) from tabItem where item_code regexp %s", ("^[0-9]{4}$",))
        max_serial = (row and row[0][0]) or 0
        doc.item_code = str(int(max_serial) + 1).zfill(4)
    else:
        group = doc.item_group
        codes = []
        # كل مستوى له كود من رقمين، وبنقف عند 4 مستويات كحد أقصى
        while group and len(codes) < 4:
            code = frappe.db.get_value("Item Group", group, "custom_item_group_code")
            parent = frappe.db.get_value("Item Group", group, "parent_item_group")
            # الجذر (مالوش أب) مش بيدخل في البادئة
            if code and parent:
                codes.append(str(code).strip())
            group = parent
        if codes:
            # من الجذر للورقة: الرئيسية الأول وبعدها الفرعية وبعدها الورقة
            prefix = "".join(codes[::-1])
            existing = frappe.get_all("Item", filters={"item_code": ["like", prefix + "%"]}, pluck="item_code")
            max_serial = 0
            for code in existing:
                tail = str(code)[len(prefix):]
                if tail.isdigit():
                    max_serial = max(max_serial, int(tail))
            doc.item_code = prefix + str(max_serial + 1).zfill(4)
        else:
            # مفيش كود للمجموعة → مسلسل عادي. الحفظ ما يترفضش في أي حال.
            row = frappe.db.sql("select max(cast(item_code as unsigned)) from tabItem where item_code regexp %s", ("^[0-9]{4}$",))
            max_serial = (row and row[0][0]) or 0
            doc.item_code = str(int(max_serial) + 1).zfill(4)
