import frappe

WORKSPACE = "إيزي أوردرز"
MODULE = "EO Bridge"
SETTINGS = "EO Bridge Settings"


def ensure_workspace():
    """قسم مستقل في السايدبار لإيزي أوردرز — بيتعمل مرة واحدة وبيفضل موجود بعد أي migrate."""
    content = [
        {"id": "hdr", "type": "header", "data": {"text": '<span class="h4">إيزي أوردرز</span>', "col": 12}},
        {
            "id": "card_main",
            "type": "card",
            "data": {
                "card_name": "الإعدادات",
                "col": 12,
                "links": [
                    {"type": "Link", "link_type": "DocType", "link_to": SETTINGS, "label": "إعدادات إيزي أوردرز"},
                ],
            },
        },
        {
            "id": "card_data",
            "type": "card",
            "data": {
                "card_name": "البيانات",
                "col": 12,
                "links": [
                    {"type": "Link", "link_type": "DocType", "link_to": "EO Order Link", "label": "ربط الأوردرات"},
                    {"type": "Link", "link_type": "DocType", "link_to": "EO Webhook Event", "label": "أحداث الويب هوك"},
                    {"type": "Link", "link_type": "DocType", "link_to": "EO Stock Sync Log", "label": "سجل مزامنة المخزون"},
                ],
            },
        },
    ]

    import json

    links = [
        {"type": "Card Break", "label": "الإعدادات", "link_count": 1},
        {"type": "Link", "label": "إعدادات إيزي أوردرز", "link_type": "DocType", "link_to": SETTINGS},
        {"type": "Card Break", "label": "البيانات", "link_count": 3},
        {"type": "Link", "label": "ربط الأوردرات", "link_type": "DocType", "link_to": "EO Order Link"},
        {"type": "Link", "label": "أحداث الويب هوك", "link_type": "DocType", "link_to": "EO Webhook Event"},
        {"type": "Link", "label": "سجل مزامنة المخزون", "link_type": "DocType", "link_to": "EO Stock Sync Log"},
    ]

    if frappe.db.exists("Workspace", WORKSPACE):
        ws = frappe.get_doc("Workspace", WORKSPACE)
    else:
        ws = frappe.new_doc("Workspace")

    ws.label = WORKSPACE
    ws.title = WORKSPACE
    ws.module = MODULE
    ws.public = 1
    ws.is_hidden = 0
    ws.parent_page = ""
    ws.icon = "integration"
    ws.sequence_id = 20.0
    ws.content = json.dumps(content, ensure_ascii=False)
    ws.set("links", [])
    for row in links:
        ws.append("links", row)
    ws.set("shortcuts", [])
    ws.append("shortcuts", {"type": "DocType", "link_to": SETTINGS, "label": "إعدادات إيزي أوردرز"})
    ws.save(ignore_permissions=True)
    frappe.db.commit()

    check = frappe.get_all("Workspace Link", filters={"parent": WORKSPACE, "link_to": SETTINGS}, fields=["label"])
    if len(check) != 1:
        frappe.throw("قسم إيزي أوردرز مش مظبوط: %s" % check)
    return ws.name
