import frappe

INTEGRATIONS = "Integrations"
CARD_LABEL = "إيزي أوردرز"
LINK_LABEL = "إعدادات إيزي أوردرز"
SETTINGS_DOCTYPE = "EasyOrders Settings"


def after_install():
    ensure_integrations_link()


def after_migrate():
    ensure_integrations_link()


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


def ensure_integrations_link():
    """بيضيف كارت «إيزي أوردرز» جوه workspace التكاملات، مرة واحدة وبس."""
    if not frappe.db.exists("Workspace", INTEGRATIONS):
        return None
    ws = frappe.get_doc("Workspace", INTEGRATIONS)
    rows = _link_dicts(ws)

    # شيل أي نسخة قديمة (كارت أو لينك) بتاعتنا عشان ميتكررش
    rows = [
        r
        for r in rows
        if not (
            (r["type"] == "Link" and r["link_to"] == SETTINGS_DOCTYPE)
            or (r["type"] == "Card Break" and (r["label"] or "").strip() == CARD_LABEL)
        )
    ]

    rows.append(
        {
            "type": "Card Break",
            "label": CARD_LABEL,
            "link_type": "",
            "link_to": "",
            "link_count": 1,
            "hidden": 0,
            "onboard": 0,
            "is_query_report": 0,
            "dependencies": "",
        }
    )
    rows.append(
        {
            "type": "Link",
            "label": LINK_LABEL,
            "link_type": "DocType",
            "link_to": SETTINGS_DOCTYPE,
            "link_count": 0,
            "hidden": 0,
            "onboard": 0,
            "is_query_report": 0,
            "dependencies": "",
        }
    )
    rows = _recount(rows)

    ws.set("links", [])
    for row in rows:
        ws.append("links", row)
    ws.save(ignore_permissions=True)
    frappe.db.commit()

    check = frappe.get_all(
        "Workspace Link",
        filters={"parent": INTEGRATIONS, "link_to": SETTINGS_DOCTYPE},
        fields=["label", "link_type", "type"],
    )
    if len(check) != 1:
        frappe.throw("كارت إيزي أوردرز مش مظبوط في %s: %s" % (INTEGRATIONS, check))
    return check[0]
