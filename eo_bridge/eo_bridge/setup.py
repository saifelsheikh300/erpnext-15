import json

import frappe

WORKSPACE = "إيزي أوردرز"
PARENT = "Integrations"
MODULE = "EO Bridge"
SETTINGS = "EO Bridge Settings"


def _content():
	return [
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


LINKS = [
	{"type": "Card Break", "label": "الإعدادات", "link_count": 1},
	{"type": "Link", "label": "إعدادات إيزي أوردرز", "link_type": "DocType", "link_to": SETTINGS},
	{"type": "Card Break", "label": "البيانات", "link_count": 3},
	{"type": "Link", "label": "ربط الأوردرات", "link_type": "DocType", "link_to": "EO Order Link"},
	{"type": "Link", "label": "أحداث الويب هوك", "link_type": "DocType", "link_to": "EO Webhook Event"},
	{"type": "Link", "label": "سجل مزامنة المخزون", "link_type": "DocType", "link_to": "EO Stock Sync Log"},
]


def ensure_parent_workspace():
	"""«التكاملات» بند أول مستوى في السايدبار — مش جوّه «الأدوات» ولا مخفي.

	مهم: `child_docs` في frappe بيتجمع بـ`parent_page == title` بتاع الأب، فأي
	workspace اتحط له parent_page غلط بيختفي من السايدبار أو بيتعمّى جوّه حد تاني.
	"""
	if not frappe.db.exists("Workspace", PARENT):
		return None

	page = frappe.get_doc("Workspace", PARENT)
	changed = False
	if (page.parent_page or "").strip():
		page.parent_page = ""
		changed = True
	if page.is_hidden:
		page.is_hidden = 0
		changed = True
	if not page.public:
		page.public = 1
		changed = True
	if changed:
		page.save(ignore_permissions=True)
		frappe.db.commit()
	return page.name


def ensure_workspace():
	"""«إيزي أوردرز» بند **جوّه** «التكاملات»، مش بند مستقل في السايدبار."""
	parent_exists = bool(frappe.db.exists("Workspace", PARENT))

	if frappe.db.exists("Workspace", WORKSPACE):
		ws = frappe.get_doc("Workspace", WORKSPACE)
	else:
		ws = frappe.new_doc("Workspace")

	ws.label = WORKSPACE
	ws.title = WORKSPACE
	ws.module = MODULE
	ws.public = 1
	ws.is_hidden = 0
	# جوه التكاملات: parent_page لازم يساوي title بتاع الأب بالحرف
	ws.parent_page = PARENT if parent_exists else ""
	ws.icon = "integration"
	ws.sequence_id = 1.0
	ws.content = json.dumps(_content(), ensure_ascii=False)
	ws.set("links", [])
	for row in LINKS:
		ws.append("links", row)
	ws.set("shortcuts", [])
	ws.append("shortcuts", {"type": "DocType", "link_to": SETTINGS, "label": "إعدادات إيزي أوردرز"})
	ws.save(ignore_permissions=True)
	frappe.db.commit()

	check = frappe.get_all("Workspace Link", filters={"parent": WORKSPACE, "link_to": SETTINGS}, fields=["label"])
	if len(check) != 1:
		frappe.throw("قسم إيزي أوردرز مش مظبوط: %s" % check)
	if parent_exists and (ws.parent_page or "") != PARENT:
		frappe.throw("إيزي أوردرز مش متحط تحت %s" % PARENT)
	return ws.name


def run():
	ensure_parent_workspace()
	name = ensure_workspace()
	parent = frappe.db.get_value("Workspace", PARENT, ["parent_page", "is_hidden", "public"], as_dict=True) if frappe.db.exists("Workspace", PARENT) else None
	print("EO_WORKSPACE=%s PARENT=%s PARENT_PARENT=%s PARENT_HIDDEN=%s" % (
		name,
		PARENT,
		(parent or {}).get("parent_page") if parent else "-",
		(parent or {}).get("is_hidden") if parent else "-",
	))
	return {"workspace": name, "parent": PARENT}
