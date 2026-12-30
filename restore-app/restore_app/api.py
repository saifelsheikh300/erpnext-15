# -*- coding: utf-8 -*-
"""تنزيل النسخة الاحتياطية من مكانها الأصلي (private/backups) — من غير أي نسخة وسيطة.

سبب وجود الملف ده: زرار «تنزيل نسخة احتياطية» في بعض الحالات بيرجّع ملف صغير فيه
رأس الميتاداتا بس (`-- begin frappe metadata`) بدل النسخة الكاملة. الـendpoint ده
بيخدم الملف الأصلي اللي على القرص، وبيتحقق من حجمه قبل ما يبعته، ولو الملف ناقص
بيرجّع خطأ واضح بدل ما يبعت ملف فاضي.
"""
import os

import frappe


def _backups_dir():
    return os.path.abspath(frappe.get_site_path("private", "backups"))


def _resolve(filename):
    base = _backups_dir()
    name = os.path.basename((filename or "").strip())
    if not name:
        frappe.throw("اسم الملف مطلوب")
    path = os.path.abspath(os.path.join(base, name))
    if not path.startswith(base + os.sep) or not os.path.exists(path):
        frappe.throw("مفيش نسخة احتياطية بالاسم ده: %s" % name)
    return path


@frappe.whitelist()
def latest_backup():
    """يرجّع أحدث نسخة احتياطية (اسم + حجم + بصمة) — للفحص السريع."""
    import hashlib

    base = _backups_dir()
    if not os.path.isdir(base):
        return {"file": None, "size": 0, "sha256": None}
    files = [f for f in os.listdir(base) if f.endswith("sql.gz")]
    if not files:
        return {"file": None, "size": 0, "sha256": None}
    newest = max(files, key=lambda f: os.path.getmtime(os.path.join(base, f)))
    path = os.path.join(base, newest)
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return {"file": newest, "size": os.path.getsize(path), "sha256": h.hexdigest()}


@frappe.whitelist()
def download_backup(filename=None):
    """يبعت الملف الأصلي نفسه (بايتات حقيقية) مع رفض الملفات الناقصة."""
    frappe.only_for(("System Manager", "Administrator"))
    path = _resolve(filename)
    size = os.path.getsize(path)
    if size < 1024:
        frappe.throw(
            "النسخة الاحتياطية ناقصة (%d بايت) — اتعمل نسخة جديدة من Backup Settings وبعدين نزّلها" % size
        )
    with open(path, "rb") as fh:
        content = fh.read()
    if len(content) != size:
        frappe.throw("قراءة الملف ناقصة (%d من %d بايت) — جرّب تاني" % (len(content), size))
    frappe.local.response.filename = os.path.basename(path)
    frappe.local.response.filecontent = content
    frappe.local.response.type = "download"
    frappe.local.response.display_content_as = "attachment"
    frappe.local.response.content_type = "application/gzip"


def redirect_backup_download():
    """هوك before_request: أي طلب على /backups/<file> يتحوّل على الـendpoint بتاعنا.

    كده التحويل من السيرفر مش من المتصفح — مفيش اعتماد على JS ولا كاش.
    """
    try:
        path = frappe.local.request.path or ""
    except Exception:
        return
    if not path.startswith("/backups/"):
        return
    name = path.split("/backups/", 1)[1]
    if not name:
        return
    from urllib.parse import quote

    frappe.local.flags.redirect_location = (
        "/api/method/restore_app.api.download_backup?filename=" + quote(name)
    )
    raise frappe.Redirect
