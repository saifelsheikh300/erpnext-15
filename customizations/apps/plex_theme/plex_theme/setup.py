import importlib.util, json, os, tempfile
import frappe


FIELDS = [
    {"dt": "Item Group", "fieldname": "custom_item_group_code", "fieldtype": "Data", "label": "كود المجموعة", "insert_after": "item_group_name", "in_list_view": 1},
    {"dt": "Stock Settings", "fieldname": "custom_item_code_mode", "fieldtype": "Select", "label": "طريقة كود السلعة", "options": "Hierarchical\nPlain", "default": "Hierarchical", "insert_after": "item_naming_by"},
]

# مجموعات السلع الأساسية: (الاسم الإنجليزي اللي ERPNext بينشئه على أي تثبيت جديد,
# الاسم العربي اللي موجود على الموقع الشغال, الكود)
# كود الصنف = كود المجموعة الأم (2) + كود المجموعة (2) + مسلسل (4)
STANDARD_GROUPS = [
    ("Products", "المنتجات", "01"),
    ("Services", "الخدمات", "02"),
    ("Raw Material", "المواد الخام", "03"),
    ("Sub Assemblies", "المجمعات الفرعية", "04"),
    ("Consumables", "مستهلك", "05"),
]

ROOT_GROUP = "All Item Groups"

# ملف ترتيب أكواد الفئات الرئيسية: item-codes/group_codes.json
# الشكل: {"groups": [{"en": "Products", "ar": "المنتجات", "code": "01"}, ...]}
# ده المصدر الوحيد للترتيب — تعدّله قبل الاستيراد والسكربت بيطبّقه زي ما هو.
GROUP_CODES_FILE = "group_codes.json"


def load_group_codes(repo):
    """ترتيب مخصص اختياري من item-codes/group_codes.json — بيرجع {اسم الفئة: الكود}.
    الافتراضي إن مفيش override: الأكواد بتتوزّع أبجديًا من القاعدة نفسها (أي لغة)."""
    path = os.path.join(repo or "", "item-codes", GROUP_CODES_FILE)
    out = {}
    if repo and os.path.exists(path):
        try:
            with open(path, encoding="utf-8") as h:
                data = json.load(h)
            rows = data.get("groups") if isinstance(data, dict) else data
            for row in rows or []:
                if isinstance(row, dict):
                    name = row.get("name") or row.get("ar") or row.get("en")
                    code = row.get("code")
                elif isinstance(row, (list, tuple)) and len(row) >= 2:
                    name, code = row[0], row[1]
                else:
                    continue
                code = str(code or "").strip()
                if not name or not (len(code) == 2 and code.isdigit()):
                    continue
                out[str(name)] = code
        except Exception as e:
            print("⚠ ملف الترتيب المخصص مش مقروء (%s) — هكمّل بالترتيب الأبجدي من القاعدة" % e)
    return out


def _common_site_config_path():
    try:
        from frappe.utils import get_bench_path
        return os.path.join(get_bench_path(), "sites", "common_site_config.json")
    except Exception:
        return os.path.abspath(os.path.join(frappe.get_site_path(), "..", "common_site_config.json"))


def enable_server_scripts():
    """server_script_enabled = 1 في common_site_config.json (مش site_config).

    من غير السطر ده الـServer Scripts مش بتشتغل خالص وسكربت توليد كود الصنف
    ما بيحصلش. الملف ده هو اللي كل المواقع بتقراه، فبيكفي إنه يتكتب مرة واحدة.
    """
    path = _common_site_config_path()
    conf = {}
    if os.path.exists(path):
        try:
            with open(path, encoding="utf-8") as h:
                conf = json.load(h) or {}
        except Exception as e:
            raise Exception("مش قادر أقرا common_site_config.json: " + str(e))
    before = conf.get("server_script_enabled")
    conf["server_script_enabled"] = 1
    if before == 1 and os.path.exists(path):
        changed = False
    else:
        changed = True
        d = os.path.dirname(path)
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".common_site_config.")
        with os.fdopen(fd, "w", encoding="utf-8") as h:
            json.dump(conf, h, indent=1, sort_keys=True, ensure_ascii=False)
            h.write("\n")
        os.replace(tmp, path)
    # نفس العملية الحالية لازم تشوف القيمة من غير restart
    try:
        frappe.conf.server_script_enabled = 1
    except Exception:
        pass
    return {"path": path, "changed": changed, "previous": before}


def verify_item_codes():
    """فحص إن كل حاجة التكويد الهرمي موجودة وشغالة، وبيرجع dict واضح."""
    conf_path = _common_site_config_path()
    common_val = None
    try:
        with open(conf_path, encoding="utf-8") as h:
            common_val = (json.load(h) or {}).get("server_script_enabled")
    except Exception:
        common_val = None
    ss = None
    if frappe.db.exists("Server Script", "Item Code Auto Hierarchical"):
        ss = frappe.db.get_value(
            "Server Script", "Item Code Auto Hierarchical",
            ["script_type", "doctype_event", "reference_doctype", "disabled"], as_dict=True)
    rows = frappe.get_all("Item Group", fields=["name", "custom_item_group_code"])
    coded = {r["name"]: r["custom_item_group_code"] for r in rows if r.get("custom_item_group_code")}
    out = {
        "server_script_enabled_common": common_val,
        "server_script_enabled_effective": int(bool(frappe.conf.get("server_script_enabled"))),
        "field_item_group_code": bool(frappe.db.exists("Custom Field", "Item Group-custom_item_group_code")),
        "field_item_code_mode": bool(frappe.db.exists("Custom Field", "Stock Settings-custom_item_code_mode")),
        "server_script_exists": bool(ss),
        "server_script_disabled": int(ss.get("disabled") or 0) if ss else None,
        "server_script_event": (ss.get("doctype_event") if ss else None),
        "server_script_doctype": (ss.get("reference_doctype") if ss else None),
        "groups_with_code": coded,
        "groups_without_code": sorted(r["name"] for r in rows if not r.get("custom_item_group_code") and r["name"] != ROOT_GROUP),
    }
    out["ok"] = bool(
        str(common_val) in ("1", "True", "true")
        and out["field_item_group_code"] and out["field_item_code_mode"]
        and out["server_script_exists"] and out["server_script_disabled"] == 0
        and out["server_script_event"] == "Before Insert"
        and out["server_script_doctype"] == "Item"
    )
    return out


def install_item_codes(repo_dir=None):
    """خطوة التكويد الهرمي كاملة: تفعيل السكربتات + الحقول + السكربتات + أكواد الفئات + الفحص.

    idempotent: تشتغل عشر مرات وتطلع نفس النتيجة، ومش بتغيّر كود مجموعة موجود.
    """
    # من غير أي arguments: النصوص مدمجة في التطبيق، والفئات بتتقرا من القاعدة.
    # repo_dir اختياري بس لو عايز ملف ترتيب مخصص من الريبو.
    repo = repo_dir or os.environ.get("CUSTOMIZATIONS_DIR") or ""
    enabled = enable_server_scripts()
    # الحقول الأول: groups() بيقرا custom_item_group_code من الداتابيز،
    # فلو الحقل لسه مش موجود (سايت جديد) الاستعلام بيفشل.
    fields_created = fields()
    override = load_group_codes(repo) if repo and os.path.isdir(repo) else {}
    gres = groups(override)
    out = {
        "server_scripts": enabled,
        "fields_created": fields_created,
        "scripts_upserted": scripts(repo),
        "groups": gres,
        "group_order": gres.get("applied_order", []),
    }
    frappe.db.commit()
    frappe.clear_cache()
    out["verify"] = verify_item_codes()
    print("== التكويد الهرمي ==")
    print("server_script_enabled في common_site_config: " + str(out["verify"]["server_script_enabled_common"]) + (" (اتكتب دلوقتي)" if enabled.get("changed") else " (كان موجود)"))
    print("جدول الفئات (الكود | الفئة | الأب):")
    for g in out["groups"]["applied_order"]:
        print("  [%s] %s  ←  %s%s" % (g["code"], g["name"], g["parent"], "  (كان ليه كود)" if g.get("kept") else ""))
    print("مجموعات ليها كود: " + str(len(out["verify"]["groups_with_code"])) + " / من غير كود: " + str(len(out["verify"]["groups_without_code"])))
    if out["verify"]["ok"]:
        print("✔ Server Script «Item Code Auto Hierarchical» موجود ومفعّل (DocType Event / Item / Before Insert)")
        print("✔ التكويد الهرمي جاهز للاستيراد")
    else:
        print("✖ التكويد الهرمي مش مكتمل — راجع القيم فوق")
    return out


# أسماء عربية للـWorkspaces اللي بتيجي جاهزة من hrms.
# الـWorkspace الجاي من تطبيق تاني بيتكتب بالإنجليزي، وبيرجع إنجليزي مع كل migrate،
# فبنعيد تسميته هنا بعد كل تثبيت أو تحديث.
WORKSPACE_NAMES = {
    "Integrations": "التكاملات",
    "Shipping Custody": "الشحن والعهد",
    "HR": "الموارد البشرية",
    "Payroll": "الرواتب",
    "Leaves": "الإجازات",
    "Expense Claims": "مطالبات المصروفات",
    "Performance": "الأداء",
    "Recruitment": "التوظيف",
    "Shift & Attendance": "الورديات والحضور",
    "Employee Lifecycle": "دورة حياة الموظف",
    "Salary Payout": "صرف الرواتب",
    "Tax & Benefits": "الضرائب والمزايا",
}

# بطاقات الشيكات وتوزيع الأرباح بتتحط جوه بند «المحاسبة» اللي موجود في ERPNext
# أصلًا، مش كـWorkspace مستقل، عشان القائمة الجانبية تفضل قصيرة ومنظمة.
ACCOUNTING_CARDS = [
    ("الشيكات", [
        ("إعدادات الحسابات الإضافية", "Accounting Extras Settings", "DocType", 0),
        ("الشيكات", "Cheque", "DocType", 0),
        ("سجل الشيكات", "Cheque Log", "DocType", 0),
        ("مراجع الشيكات", "Cheque Reference", "DocType", 0),
        ("أرصدة الشيكات", "Cheque Balances", "Report", 1),
        ("الشيكات المستحقة قريبًا", "Cheques Due Soon", "Report", 1),
    ]),
    ("توزيع الأرباح", [
        ("الشركاء", "Partner", "DocType", 0),
        ("توزيع الأرباح", "Profit Distribution", "DocType", 0),
        ("حصص الأرباح", "Profit Share", "DocType", 0),
        ("حصة الشريك", "Partner Equity", "Report", 1),
    ]),
]

# كروت التكاملات بتتحط جوه Workspace «Integrations» الأصلي بتاع ERPNext
# (النسخ الاحتياطي، جوجل، المصادقة، الويب هوك) — مش Workspace جديد بنفس الاسم.
INTEGRATION_CARDS = [
    ("إيزي أوردرز", [
        ("إعدادات إيزي أوردرز", "EasyOrders Settings", "DocType", 0),
        ("أوردرات إيزي أوردرز", "EasyOrders Order", "DocType", 0),
        ("ربط الأصناف", "EasyOrders Item Map", "DocType", 0),
        ("سجل المزامنة", "EasyOrders Log", "DocType", 0),
        ("دليل التكامل للمبرمج", "Integration Guide", "DocType", 0),
    ]),
    ("الفاتورة الإلكترونية", [
        ("إعدادات الفاتورة الإلكترونية", "ETA Settings", "DocType", 0),
        ("سجل الإرسال للمصلحة", "ETA Submission Log", "DocType", 0),
    ]),
    ("النسخ الاحتياطية", [
        ("تحميل نسخة احتياطية", "restore_backups", "Page", 0),
        ("رفع نسخة احتياطية", "Database Restore", "DocType", 0),
    ]),
    # التوثيق: دليل النسخ الاحتياطي والاسترجاع (مصدره docs/BACKUP-RESTORE.md)
    ("التوثيق", [
        ("النسخ الاحتياطي والاسترجاع", "Backup Guide", "DocType", 0),
    ]),
]

# الـWorkspaces القديمة اللي كانت لوحدها قبل ما ننقلهم جوه المحاسبة
OLD_EXTRA_WORKSPACES = ("Cheques", "Equity")


def fields():
    n = 0
    doctypes = []
    for f in FIELDS:
        if f["dt"] not in doctypes:
            doctypes.append(f["dt"])
        if frappe.db.exists("Custom Field", f["dt"] + "-" + f["fieldname"]):
            continue
        d = frappe.new_doc("Custom Field"); d.update(f); d.insert(ignore_permissions=True); n += 1
    # ضمان إن العمود موجود في الداتابيز فعلًا (مش بس الـCustom Field) قبل أي SELECT عليه.
    frappe.db.commit()
    for dt in doctypes:
        frappe.clear_cache(doctype=dt)
        frappe.db.updatedb(dt)
    frappe.db.commit()
    return n


def _bundled_scripts():
    """نصوص السكربتات المدمجة جوه التطبيق (plex_theme/item_codes_assets.py)."""
    from plex_theme.item_codes_assets import (
        CLIENT_SCRIPT_ITEM,
        CLIENT_SCRIPT_ITEM_GROUP,
        SERVER_SCRIPT,
    )
    return SERVER_SCRIPT, CLIENT_SCRIPT_ITEM, CLIENT_SCRIPT_ITEM_GROUP


def scripts(repo=None):
    """بيركّب/يحدّث الـServer Script وسكربتات الكلاينت.

    النصوص بتيجي مدمجة جوه التطبيق، فالدالة تشتغل من غير أي ملفات خارجية:
        bench --site site1.local execute plex_theme.setup.install_item_codes
    ولو التطبيق قديم ومفيهوش الملف المدمج، بنقرا من الريبو لو repo_dir اتمرّر.
    """
    try:
        server, client, group = _bundled_scripts()
        source = "مدمج في التطبيق"
    except Exception:
        if not repo:
            raise Exception("نصوص السكربتات مش موجودة في التطبيق — مرّر repo_dir")
        def rd(p):
            with open(os.path.join(repo, "item-codes", p), encoding="utf-8") as h:
                return h.read()
        server, client, group = rd("server_script.py"), rd("client_script.js"), rd("item_group_client.js")
        source = repo
    jobs = [("Item Code Auto Hierarchical", "Server Script", {"script_type": "DocType Event", "doctype_event": "Before Insert", "reference_doctype": "Item", "script": server}),
            ("Item Code Auto From Group", "Client Script", {"dt": "Item", "view": "Form", "script": client}),
            ("Item Group Code Hint", "Client Script", {"dt": "Item Group", "view": "Form", "script": group})]
    for name, dt, payload in jobs:
        if frappe.db.exists(dt, name):
            d = frappe.get_doc(dt, name); d.update(payload); d.flags.ignore_permissions = True; d.save()
        else:
            d = frappe.new_doc(dt); d.name = name; d.update(payload); d.insert(ignore_permissions=True)
    return {"count": len(jobs), "source": source}


def groups(override=None):
    """أكواد الفئات: الرئيسية من القاعدة أبجديًا 01..N، والفرعية أبجديًا 01..N جوه كل أب،
    والحفيدة كمان. أي فئة ليها كود مش بتتغيّر، والأكواد الجديدة متسلسلة من غير فراغات.

    مفيش قايمة فئات ثابتة: الفئات بتتقرا من القاعدة نفسها بأي اسم وبأي لغة.
    override = {"اسم الفئة": "كود"} لو عايز ترتيب مخصص.
    """
    override = override or {}
    rows = frappe.get_all("Item Group", fields=["name", "parent_item_group", "custom_item_group_code"],
                          order_by="name asc")
    by_parent = {}
    for r in rows:
        if r["name"] == ROOT_GROUP:
            continue
        by_parent.setdefault(r["parent_item_group"] or "", []).append(r)

    created, coded, kept, applied = [], [], [], []

    def set_code(name, have, parent, counter):
        if have:
            kept.append((name, have))
            applied.append({"name": name, "parent": parent, "code": have, "kept": True})
            return
        if name in override:
            code = override[name]
        else:
            code = str(counter[0]).zfill(2) if counter[0] < 100 else str(counter[0])
            counter[0] += 1
        frappe.db.set_value("Item Group", name, "custom_item_group_code", code)
        coded.append((name, code))
        applied.append({"name": name, "parent": parent, "code": code, "kept": False})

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
    return {"created": created, "coded": coded, "same_code_left_alone": kept, "applied_order": applied}


def _has_arabic(text):
    return any("\u0600" <= ch <= "\u06FF" for ch in (text or ""))


def workspaces():
    """الـtitle هو اللي بيعمل راوت القائمة الجانبية: href = /app/ + slug(title).

    فلازم title/label يبقوا زي الـname الإنجليزي بالظبط، والعربي ييجي من الترجمة
    (workspace_translations) اللي بتغيّر النص المعروض بس:
        <span class="sidebar-item-label">${__(item.title)}</span>
    وده نفس اللي ERPNext بيعمله مع «Accounting» → «المحاسبة» وراوت /app/accounting.

    وكمان بتنضّف أي title عربي قديم سيبه إصدار قبل كده، وتخفي workspace إيزي أوردرز
    القديم اللي بقى Integrations.
    """
    fixed = {}
    try:
        rows = frappe.get_all("Workspace", fields=["name", "title", "label", "public", "is_hidden"])
        for r in rows:
            want = {}
            if r.name in WORKSPACE_NAMES:
                if r.get("title") != r.name:
                    want["title"] = r.name
                if r.get("label") != r.name:
                    want["label"] = r.name
                if not r.get("public"):
                    want["public"] = 1
                if r.get("is_hidden"):
                    want["is_hidden"] = 0
            elif _has_arabic(r.get("title")):
                # عنوان عربي على workspace اسمه إنجليزي = راوت عربي وPage not found
                want["title"] = r.name
                if _has_arabic(r.get("label")):
                    want["label"] = r.name
            if want:
                frappe.db.set_value("Workspace", r.name, want, update_modified=False)
                fixed[r.name] = want
        if frappe.db.exists("Workspace", "EasyOrders"):
            frappe.db.set_value("Workspace", "EasyOrders", {"is_hidden": 1, "public": 0}, update_modified=False)
            fixed["EasyOrders"] = "hidden"
        frappe.clear_cache()
    except Exception as e:
        return {"fixed": fixed, "error": str(e)}
    return fixed


def workspace_translations():
    """ترجمة أسماء الـWorkspaces للعربي من غير ما نلمس الـtitle (اللي بيعمل الراوت)."""
    added = {}
    try:
        for name, ar in WORKSPACE_NAMES.items():
            nm = frappe.db.get_value("Translation", {"language": "ar", "source_text": name})
            if nm:
                if frappe.db.get_value("Translation", nm, "translated_text") != ar:
                    frappe.db.set_value("Translation", nm, "translated_text", ar, update_modified=False)
            else:
                frappe.get_doc({"doctype": "Translation", "language": "ar",
                                "source_text": name, "translated_text": ar}).insert(ignore_permissions=True)
            added[name] = ar
        frappe.clear_cache()
    except Exception as e:
        return {"translations": added, "error": str(e)}
    return added


def integrations_workspace():
    """كروت إيزي أوردرز والفاتورة الإلكترونية جوه Workspace «Integrations» الأصلي.

    «Integrations» موجود أصلًا في ERPNext (النسخ الاحتياطي، جوجل، المصادقة، الويب هوك)،
    وكان عندنا Workspace تاني بنفس الاسم فبيتعارض معاه و`/app/integrations` بيفتح
    واحد منهم بس. فبقينا نحط كروتنا جوه الأصلي، والـWorkspace القديم «EasyOrders»
    بيتخفي. البطاقات بتتضاف مرة واحدة بس (بنفحص الـCard Break بالاسم).
    """
    out = {}
    if frappe.db.exists("Workspace", "EasyOrders"):
        frappe.db.set_value("Workspace", "EasyOrders", {"is_hidden": 1, "public": 0}, update_modified=False)
        out["hidden"] = ["EasyOrders"]
    # الـWorkspace المستقل «النسخ الاحتياطية» بيتخفي: مكانه بقى جوه أدوات (Integrations).
    if frappe.db.exists("Workspace", "النسخ الاحتياطية"):
        frappe.db.set_value("Workspace", "النسخ الاحتياطية", {"is_hidden": 1, "public": 0}, update_modified=False)
        out.setdefault("hidden", []).append("النسخ الاحتياطية")
    if not frappe.db.exists("Workspace", "Integrations"):
        out["error"] = "مفيش Workspace اسمه Integrations"
        return out
    # لو نسخة قديمة من التطبيق كانت عملت Workspace بنفس الاسم وغيّرت محتواه،
    # نرجّع نسخة ERPNext الأصلية الأول (best-effort: لو المسار مش موجود بنكمّل عادي).
    for module in ("ERPNext", "Setup", "erpnext", "setup"):
        try:
            frappe.reload_doc(module, "workspace", "integrations", force=True)
            out["restored_from"] = module
            break
        except Exception:
            continue
    ws = frappe.get_doc("Workspace", "Integrations")
    have = {r.label for r in ws.links if r.type == "Card Break"}
    added = []
    for card, links in INTEGRATION_CARDS:
        if card in have:
            continue
        ws.append("links", {"type": "Card Break", "label": card, "link_count": len(links),
                            "hidden": 0, "onboard": 0, "is_query_report": 0})
        for label, to, link_type, is_report in links:
            ws.append("links", {"type": "Link", "label": label, "link_to": to, "link_type": link_type,
                                "is_query_report": is_report, "dependencies": "", "hidden": 0, "onboard": 0})
        added.append(card)
    if added:
        try:
            blocks = frappe.parse_json(ws.content) if ws.content else []
        except Exception:
            blocks = []
        if not isinstance(blocks, list):
            blocks = []
        cards_there = {b.get("data", {}).get("card_name") for b in blocks
                       if isinstance(b, dict) and b.get("type") == "card"}
        for card in added:
            if card in cards_there:
                continue
            blocks.append({"id": "igx-" + str(len(blocks)), "type": "card",
                           "data": {"card_name": card, "col": 6}})
        ws.content = frappe.as_json(blocks)
        ws.flags.ignore_permissions = True
        ws.save()
    out["added"] = added
    return out


def accounting_workspace():
    """تضيف بطاقات الشيكات وتوزيع الأرباح جوه بند «المحاسبة»، وتخفي الـWorkspaces القديمة.

    بتشتغل بس لو accounting_extras متثبت، وآمنة تتشغّل كل مرة.
    """
    out = {}
    if "accounting_extras" not in frappe.get_installed_apps():
        return {"skipped": "accounting_extras مش متثبت"}
    for name in OLD_EXTRA_WORKSPACES:
        if frappe.db.exists("Workspace", name):
            frappe.db.set_value("Workspace", name, {"is_hidden": 1, "public": 0}, update_modified=False)
            out.setdefault("hidden", []).append(name)
    if not frappe.db.exists("Workspace", "Accounting"):
        out["error"] = "مفيش Workspace اسمه Accounting"
        return out
    ws = frappe.get_doc("Workspace", "Accounting")
    have = {r.label for r in ws.links if r.type == "Card Break"}
    added = []
    for card, links in ACCOUNTING_CARDS:
        if card in have:
            continue
        ws.append("links", {"type": "Card Break", "label": card, "link_count": len(links),
                            "hidden": 0, "onboard": 0, "is_query_report": 0})
        for label, to, link_type, is_report in links:
            ws.append("links", {"type": "Link", "label": label, "link_to": to, "link_type": link_type,
                                "is_query_report": is_report, "dependencies": "", "hidden": 0, "onboard": 0})
        added.append(card)
    if added:
        try:
            blocks = frappe.parse_json(ws.content) if ws.content else []
        except Exception:
            blocks = []
        if not isinstance(blocks, list):
            blocks = []
        cards_there = {b.get("data", {}).get("card_name") for b in blocks
                       if isinstance(b, dict) and b.get("type") == "card"}
        for card in added:
            if card in cards_there:
                continue
            blocks.append({"id": "acx-" + str(len(blocks)), "type": "card",
                           "data": {"card_name": card, "col": 4}})
        ws.content = frappe.as_json(blocks)
        ws.flags.ignore_permissions = True
        ws.save()
    out["added"] = added
    return out


UOMS = [
    ("Nos", 1),
    ("Unit", 1),
    ("Kg", 0),
    ("Meter", 0),
    ("Box", 1),
    ("Pair", 1),
]


def uoms():
    """وحدات القياس الأساسية اللي erpnext بيفترض إنها موجودة.

    سايتات كتير بتطلع و`tabUOM` فاضية (الـfixtures مش اتحمّلت)، وأي صنف جديد
    بيفشل بـ «Could not find Default Unit of Measure: Nos». فبنعملها هنا.
    """
    created, existing = [], []
    try:
        for name, whole in UOMS:
            if frappe.db.exists("UOM", name):
                existing.append(name)
                continue
            frappe.get_doc({
                "doctype": "UOM",
                "uom_name": name,
                "enabled": 1,
                "must_be_whole_number": whole,
            }).insert(ignore_permissions=True)
            created.append(name)
        frappe.db.commit()
    except Exception as e:
        return {"created": created, "existing": existing, "error": str(e)}
    return {"created": created, "existing": existing}


# البيانات الأساسية اللي erpnext بيفترض إنها موجودة: (doctype, name, parent, is_group)
MASTERS = [
    ("Customer Group", "All Customer Groups", None, 1),
    ("Customer Group", "Individual", "All Customer Groups", 0),
    ("Customer Group", "Commercial", "All Customer Groups", 0),
    ("Supplier Group", "All Supplier Groups", None, 1),
    ("Supplier Group", "Local", "All Supplier Groups", 0),
    ("Supplier Group", "International", "All Supplier Groups", 0),
    ("Territory", "All Territories", None, 1),
    ("Territory", "Egypt", "All Territories", 0),
    ("Item Group", "All Item Groups", None, 1),
    ("Item Group", "Products", "All Item Groups", 0),
    ("Item Group", "Consumable", "All Item Groups", 0),
    ("Warehouse Type", "Transit", None, 0),
    ("Warehouse Type", "Receiving", None, 0),
    ("Warehouse Type", "Dispatch", None, 0),
]


def _master_doc(doctype, name, parent, is_group):
    """يبني المستند بأسماء الحقول الصح لكل دوك تايب (v15 محتاج Supplier Group وWarehouse Type كمان)."""
    doc = {"doctype": doctype}
    if doctype == "Customer Group":
        doc.update({"is_group": is_group, "customer_group_name": name})
        if parent:
            doc["parent_customer_group"] = parent
    elif doctype == "Supplier Group":
        doc.update({"is_group": is_group, "supplier_group_name": name})
        if parent:
            doc["parent_supplier_group"] = parent
    elif doctype == "Item Group":
        doc.update({"is_group": is_group, "item_group_name": name})
        if parent:
            doc["parent_item_group"] = parent
    elif doctype == "Territory":
        doc.update({"is_group": is_group, "territory_name": name})
        if parent:
            doc["parent_territory"] = parent
    elif doctype == "Warehouse Type":
        doc["name"] = name
    else:
        doc.update({"is_group": is_group, "name": name})
        if parent:
            doc[parent[0]] = parent[1]
    return doc


def masters():
    """مجموعات العملاء والمناطق ووحدات القياس — الجذور الأول وبعدها الأبناء.

    على سايت جديد الـfixtures ساعات مش بتتحمّل، فـtabCustomer Group وtabTerritory
    بيطلعوا فاضيين تمامًا (ولا حتى الجذور)، وأول عميل بيفشل بـ
    «Could not find Customer Group: Individual» أو «Could not find Territory: Egypt».
    """
    created, existing, errors = [], [], []
    for doctype, name, parent, is_group in MASTERS:
        try:
            if frappe.db.exists(doctype, name):
                existing.append(name)
                continue
            doc = _master_doc(doctype, name, parent, is_group)
            frappe.get_doc(doc).insert(ignore_permissions=True)
            created.append(name)
        except Exception as e:
            errors.append("%s/%s: %s" % (doctype, name, e))
    out = {"created": created, "existing": existing, "errors": errors}
    try:
        out["uoms"] = uoms()
    except Exception as e:
        out["uoms"] = "خطأ: " + str(e)
    try:
        frappe.db.commit()
    except Exception:
        pass
    return out


def languages():
    """الترجمة العربية مبتتطبقش غير لما لغة السايت ولغة المستخدم تبقى ar.

    فبنخليها ar من هنا عشان أي تثبيت جديد يطلع عربي من غير خطوة يدوية.
    ملاحظة: ده بيغيّر لغة العرض بس — أسماء الـworkspaces بتفضل إنجليزي في الداتابيز
    فالروابط تفضل /app/<english-name>.
    """
    out = {}
    try:
        frappe.db.set_single_value("System Settings", "language", "ar")
        out["system_settings"] = "ar"
    except Exception as e:
        out["system_settings"] = "خطأ: " + str(e)
    try:
        users = frappe.get_all("User", filters={"enabled": 1, "user_type": "System User"}, pluck="name")
        for u in users:
            frappe.db.set_value("User", u, "language", "ar", update_modified=False)
        out["users"] = {"count": len(users), "sample": users[:5]}
    except Exception as e:
        out["users"] = "خطأ: " + str(e)
    try:
        frappe.db.commit()
    except Exception:
        pass
    return out


def apply_workspaces():
    """بند واحد بيتنادى من after_migrate: أسماء الموارد البشرية + بطاقات المحاسبة."""
    out = {}
    for name, fn in (("masters", masters), ("names", workspaces), ("translations", workspace_translations), ("integrations", integrations_workspace), ("accounting", accounting_workspace)):
        try:
            out[name] = fn()
        except Exception as e:
            out[name] = "خطأ: " + str(e)
    try:
        frappe.clear_cache()
    except Exception:
        pass
    return out


def translations(repo):
    p = os.path.join(repo, "translations", "apply_translations.py")
    spec = importlib.util.spec_from_file_location("shrh_tr", p)
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    return {"rows": m.translations(), "labels": m.labels()}


def check():
    """فحص سريع بعد التثبيت: بيرجع True/False لكل حاجة المفروض تكون موجودة."""
    rows = frappe.get_all("Item Group", fields=["name", "custom_item_group_code"])
    coded = {r["name"]: r["custom_item_group_code"] for r in rows if r["custom_item_group_code"]}
    missing = sorted(r["name"] for r in rows if not r["custom_item_group_code"] and r["name"] != ROOT_GROUP)
    return {
        "server_script_enabled": int(bool(frappe.conf.get("server_script_enabled"))),
        "app_installed": "plex_theme" in frappe.get_installed_apps(),
        "field_item_group_code": bool(frappe.db.exists("Custom Field", "Item Group-custom_item_group_code")),
        "field_item_code_mode": bool(frappe.db.exists("Custom Field", "Stock Settings-custom_item_code_mode")),
        "server_script": bool(frappe.db.exists("Server Script", "Item Code Auto Hierarchical")),
        "server_script_disabled": frappe.db.get_value("Server Script", "Item Code Auto Hierarchical", "disabled") if frappe.db.exists("Server Script", "Item Code Auto Hierarchical") else None,
        "server_script_enabled_common": verify_item_codes().get("server_script_enabled_common"),
        "client_script_item": bool(frappe.db.exists("Client Script", "Item Code Auto From Group")),
        "client_script_item_group": bool(frappe.db.exists("Client Script", "Item Group Code Hint")),
        "groups_with_code": coded,
        "groups_without_code": missing,
    }


def run(repo_dir=None):
    repo = repo_dir or os.environ.get("CUSTOMIZATIONS_DIR")
    if not repo or not os.path.isdir(repo):
        raise Exception('pass --kwargs {"repo_dir": "/path/to/repo/customizations"}')
    guide = None
    backup_guide = None
    try:
        from plex_theme import guide as guide_mod
        guide = guide_mod.refresh(repo)
        try:
            backup_guide = guide_mod.refresh_backup(repo)
        except Exception as e:
            backup_guide = {"ok": False, "error": str(e)}
    except Exception as e:
        guide = {"ok": False, "error": str(e)}
    out = {"item_codes": install_item_codes(repo), "workspaces": apply_workspaces(), "languages": languages(), "guide": guide, "backup_guide": backup_guide, "translations": translations(repo), "ui_strings": ui_strings()}
    frappe.db.commit(); frappe.clear_cache(); print(out)
    return out

def branding():
    """اللوجو والفافيكون من ملفات التطبيق نفسه (public/) — مش صفوف بتتحفظ في الداتابيز.

    لو التطبيق فيه public/images/logo.png بيتكتب في Website Settings أوتوماتيك،
    فأي استرجاع داتابيز من جهاز تاني بيمسح الصفوف → الـafter_migrate بيرجّعها.
    """
    out = {"logo": None}
    base = os.path.join(os.path.dirname(os.path.abspath(__file__)), "public")
    found = None
    for rel in ("images/logo.png", "images/logo.svg", "logo.png", "logo.svg"):
        if os.path.exists(os.path.join(base, rel)):
            found = "/assets/plex_theme/" + rel
            break
    if not found:
        out["note"] = "مفيش ملف لوجو في التطبيق (public/images/logo.png) — اللوجو لسه من الداتابيز"
        return out
    try:
        ws = frappe.get_doc("Website Settings")
        changed = False
        for field in ("app_logo", "favicon"):
            if ws.get(field) != found:
                ws.set(field, found)
                changed = True
        if changed:
            ws.flags.ignore_permissions = True
            ws.save()
        out["logo"] = found
        out["changed"] = changed
    except Exception as e:
        out["error"] = str(e)
    return out


def after_migrate():
    """هوك after_migrate: أي migrate أو استرجاع داتابيز بيرجّع الشكل والتكويد لوحدهم.

    ده اللي بيخلي التركيب النظيف يطلع بالشكل من أول لحظة، والاسترجاع مايقلبش الشكل.
    """
    out = {}
    try:
        out["theme"] = reapply_theme()
    except Exception as e:
        out["theme"] = "خطأ: " + str(e)
    try:
        out["branding"] = branding()
    except Exception as e:
        out["branding"] = "خطأ: " + str(e)
    print(out)
    return out


def reapply_theme():
    """يرجّع شكل الموقع + التكويد الهرمي من غير أي ملفات من الريبو.

    بتتنادى بعد أي تفريت (factory reset) أو استرجاع، عشان الشكل يرجع تلقائي:
        bench --site site1.local execute plex_theme.setup.reapply_theme
    """
    out = {}
    for name, fn in (("workspaces", apply_workspaces), ("languages", languages),
                     ("ui_strings", ui_strings), ("item_codes", install_item_codes)):
        try:
            out[name] = fn()
        except Exception as e:
            out[name] = "خطأ: " + str(e)
    try:
        frappe.db.commit()
        frappe.clear_cache()
    except Exception:
        pass
    return out


def theme_health():
    """أرقام مختصرة تقول إن الشكل اتطبق فعلًا (بتتنادى من سكربت التفريت)."""
    out = {}
    try:
        out["arabic_translations"] = frappe.db.count("Translation", {"language": "ar"})
    except Exception as e:
        out["arabic_translations"] = "خطأ: " + str(e)
    try:
        out["arabic_workspaces"] = frappe.db.count("Translation", {"language": "ar", "source_text": ["in", list(WORKSPACE_NAMES)]})
    except Exception as e:
        out["arabic_workspaces"] = "خطأ: " + str(e)
    try:
        out["language"] = frappe.db.get_single_value("System Settings", "language")
    except Exception as e:
        out["language"] = "خطأ: " + str(e)
    try:
        out["item_code_fields"] = bool(frappe.db.exists("Custom Field", "Item Group-custom_item_group_code"))
        out["item_code_script"] = bool(frappe.db.exists("Server Script", "Item Code Auto Hierarchical"))
    except Exception as e:
        out["item_code_fields"] = "خطأ: " + str(e)
    return out


def ui_strings():
    """ترجمات الواجهة اللي مش في ملفات .po — نفس القاموس اللي في v16."""
    import json as _json
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ui_strings_ar.json")
    if not os.path.exists(path):
        return {"skipped": "no ui_strings_ar.json"}
    data = _json.loads(open(path, encoding="utf-8").read())
    added = 0
    for src, ar in data.items():
        if not src or not ar:
            continue
        nm = frappe.db.get_value("Translation", {"language": "ar", "source_text": src})
        if nm:
            if frappe.db.get_value("Translation", nm, "translated_text") != ar:
                frappe.db.set_value("Translation", nm, "translated_text", ar, update_modified=False)
        else:
            frappe.get_doc({"doctype": "Translation", "language": "ar",
                            "source_text": src, "translated_text": ar}).insert(ignore_permissions=True)
            added += 1
    frappe.db.commit()
    return {"added": added, "total": len(data)}
