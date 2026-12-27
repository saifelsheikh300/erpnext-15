import os

import frappe


def group(name, parent, is_group):
    if not frappe.db.exists("Item Group", name):
        frappe.get_doc({"doctype": "Item Group", "item_group_name": name, "parent_item_group": parent,
                        "is_group": is_group}).insert(ignore_permissions=True)


def _pick_model():
    """Groq first: it is the provider the live site already runs. Gemini only as a fallback."""
    name = frappe.db.get_value("Flow Model", {"provider": "groq", "enabled": 1}, "name")
    if name:
        return name
    groq_key = os.environ.get("GROQ_API_KEY")
    if groq_key:
        if not frappe.db.exists("Flow Provider", "groq"):
            frappe.get_doc({"doctype": "Flow Provider", "provider": "groq", "enabled": 1,
                            "api_key": groq_key}).insert(ignore_permissions=True)
        else:
            frappe.db.set_value("Flow Provider", "groq", {"enabled": 1, "api_key": groq_key},
                                update_modified=False)
        return frappe.get_doc({"doctype": "Flow Model", "title": "Groq gpt-oss-120b", "enabled": 1,
                               "provider": "groq", "model_id": "openai/gpt-oss-120b",
                               "context_window": 131072}).insert(ignore_permissions=True).name
    key = os.environ.get("GEMINI_API_KEY")
    if not key:
        raise frappe.ValidationError("no Groq model seeded and no GROQ_API_KEY/GEMINI_API_KEY set")
    if not frappe.db.exists("Flow Provider", "gemini"):
        frappe.get_doc({"doctype": "Flow Provider", "provider": "gemini", "enabled": 1,
                        "api_key": key}).insert(ignore_permissions=True)
    return frappe.db.get_value("Flow Model", {"provider": "gemini"}, "name") or frappe.get_doc(
        {"doctype": "Flow Model", "title": "Gemini", "enabled": 1, "provider": "gemini",
         "model_id": "gemini-3.5-flash-lite", "context_window": 1048576}).insert(ignore_permissions=True).name


def run():
    model = _pick_model()
    frappe.db.set_value("Flow Agent", "Flow Fast", "model", model)
    group("All Item Groups", "", 1)
    group("Products", "All Item Groups", 1)
    frappe.db.set_value("Item Group", "Products", "is_group", 1)
    group("Ceramics", "Products", 0)
    if not frappe.db.exists("UOM", "Nos"):
        frappe.get_doc({"doctype": "UOM", "uom_name": "Nos"}).insert(ignore_permissions=True)
    frappe.db.set_value("User", "Administrator", "language", "ar")
    frappe.db.set_single_value("Website Settings", "disable_signup", 1)
    frappe.db.commit()
