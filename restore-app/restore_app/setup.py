import json
import os

import frappe

FIXTURE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "restore_app", "fixtures", "workspace.json")
LABEL = "النسخ الاحتياطية"
TOOLS = "Tools"
DATA_CARD = "Data"
LINK_LABEL = "استيراد النسخة الاحتياطية"


def after_install():
    load_workspace()
    ensure_tools_data_link()


def after_migrate():
    load_workspace()
    ensure_tools_data_link()
    # لو استرجاع قديم اتقطع وساب الموقع على قاعدة مؤقتة، نرجّعه
    try:
        from restore_app.restore_app.doctype.database_restore.database_restore import (
            recover_if_stuck,
        )

        recover_if_stuck()
    except Exception:
        pass


def load_workspace():
    data = json.load(open(FIXTURE, encoding="utf-8"))
    if isinstance(data, list):
        data = data[0]
    if frappe.db.exists("Workspace", LABEL):
        ws = frappe.get_doc("Workspace", LABEL)
    else:
        ws = frappe.new_doc("Workspace")
    ws.label = LABEL
    ws.title = LABEL
    ws.module = "Restore App"
    ws.public = 1
    # الـworkspace نفسه مخفي: اللينك بيظهر جوه الأدوات > البيانات.
    ws.is_hidden = 1
    ws.parent_page = TOOLS
    ws.sequence_id = 1.0
    ws.icon = "backup"
    content = data["content"]
    ws.content = content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)
    ws.set("links", [])
    for row in data["links"]:
        ws.append("links", row)
    ws.set("shortcuts", [])
    for row in data.get("shortcuts") or []:
        ws.append("shortcuts", row)
    ws.save(ignore_permissions=True)
    frappe.db.commit()
    return ws.name


def _link_dicts(ws):
    out = []
    for row in ws.links:
        out.append(
            {
                "type": row.type,
                "label": row.label,
                "link_type": row.link_type,
                "link_to": row.link_to,
                "link_count": row.link_count or 0,
                "hidden": row.hidden or 0,
                "onboard": row.onboard or 0,
                "is_query_report": row.is_query_report or 0,
                "dependencies": row.dependencies or "",
            }
        )
    return out


def _recount(rows):
    """link_count بتاع كل Card Break = عدد اللينكات اللي بعده لحد الكارت اللي بعده."""
    for i, row in enumerate(rows):
        if row["type"] != "Card Break":
            continue
        n = 0
        for nxt in rows[i + 1 :]:
            if nxt["type"] == "Card Break":
                break
            n += 1
        row["link_count"] = n
    return rows


def ensure_tools_data_link():
    """بيضيف «استيراد النسخة» جوه الأدوات > البيانات، وبيشيل أي نسخة قديمة مكررة."""
    if not frappe.db.exists("Workspace", TOOLS):
        return None
    ws = frappe.get_doc("Workspace", TOOLS)
    rows = _link_dicts(ws)

    # نشيل أي لينك قديم لنفس الصفحة (عشان ميتكررش)
    rows = [r for r in rows if not (r["type"] == "Link" and r["link_to"] == "restore_backups")]

    idx = None
    for i, row in enumerate(rows):
        if row["type"] == "Card Break" and (row["label"] or "").strip() in (DATA_CARD, "البيانات"):
            idx = i
            break
    if idx is None:
        return None  # مفيش كارت البيانات — مش بنلمس حاجة

    # آخر لينك جوه كارت البيانات
    insert_at = idx + 1
    for j in range(idx + 1, len(rows)):
        if rows[j]["type"] == "Card Break":
            break
        insert_at = j + 1

    rows.insert(
        insert_at,
        {
            "type": "Link",
            "label": LINK_LABEL,
            "link_type": "Page",
            "link_to": "restore_backups",
            "link_count": 0,
            "hidden": 0,
            "onboard": 0,
            "is_query_report": 0,
            "dependencies": "",
        },
    )
    rows = _recount(rows)

    ws.set("links", [])
    for row in rows:
        ws.append("links", row)
    ws.save(ignore_permissions=True)
    frappe.db.commit()

    check = frappe.get_all(
        "Workspace Link",
        filters={"parent": TOOLS, "link_to": "restore_backups"},
        fields=["label", "link_type", "type"],
    )
    if len(check) != 1:
        frappe.throw("لينك «%s» جوه %s مش مظبوط: %s" % (LINK_LABEL, TOOLS, check))
    return check[0]
