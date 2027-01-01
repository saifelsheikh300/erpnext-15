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
def _content_type(name):
    """نوع الملف حسب امتداده — النسخة فيها gz وtar وjson."""
    if name.endswith(".json"):
        return "application/json"
    if name.endswith(".tar"):
        return "application/x-tar"
    if name.endswith(".sql.gz"):
        return "application/gzip"
    return "application/octet-stream"


@frappe.whitelist()
def download_backup(filename=None):
    """يبعت الملف الأصلي نفسه (بايتات حقيقية) مع رفض الملفات الناقصة."""
    frappe.only_for(("System Manager", "Administrator"))
    path = _resolve(filename)
    name = os.path.basename(path)
    size = os.path.getsize(path)
    # site_config_backup.json بيطلع صغير بطبيعته (~١٠٠ بايت) — نطلب إنه مش فاضي بس
    min_size = 1 if name.endswith("-site_config_backup.json") else 1024
    if size < min_size:
        frappe.throw(
            "النسخة الاحتياطية ناقصة (%d بايت) — اتعمل نسخة جديدة من Backup Settings وبعدين نزّلها" % size
        )
    with open(path, "rb") as fh:
        content = fh.read()
    if len(content) != size:
        frappe.throw("قراءة الملف ناقصة (%d من %d بايت) — جرّب تاني" % (len(content), size))
    frappe.local.response.filename = name
    frappe.local.response.filecontent = content
    frappe.local.response.type = "download"
    frappe.local.response.display_content_as = "attachment"
    frappe.local.response.content_type = _content_type(name)


def fix_backup_headers(response=None, request=None):
    """هوك after_request: ردود /backups/ بتطلع من غير Content-Encoding.

    السبب: frappe بيخدم ملف `.sql.gz` بـ`Content-Encoding: gzip` (من werkzeug send_file)،
    والمتصفح بيفك الضغط فيطلع ملف تالف/ناقص. بنشيل الهيدر ونحدد النوع صح، وكمان
    بنمنع الكاش عشان ما يترجعش نسخة قديمة (304).
    """
    try:
        path = ""
        if request is not None:
            path = getattr(request, "path", "") or ""
        else:
            req = getattr(frappe.local, "request", None)
            path = getattr(req, "path", "") or ""
        is_backup = path.startswith("/backups/") or "restore_app.api.download_backup" in path
        if not is_backup:
            return response
        headers = getattr(response, "headers", None)
        if headers is None:
            return response
        headers.pop("Content-Encoding", None)
        fname = ""
        try:
            args = getattr(getattr(frappe.local, "request", None), "args", None) or {}
            fname = args.get("filename") or ""
        except Exception:
            fname = ""
        headers["Content-Type"] = _content_type(os.path.basename(fname)) if fname else "application/gzip"
        headers["Cache-Control"] = "no-store"
    except Exception:
        pass
    return response

@frappe.whitelist()
def take_backup(with_files=1):
    """نسخة احتياطية كاملة (قاعدة + ملفات) من غير تيرمنال.

    بيتنادى من زرار «خُد نسخة احتياطية» على صفحة /app/backups.
    بيرجّع الملفات اللي اتكتبت في النسخة دي (اسم + حجم + لينك تنزيل) عشان
    المستخدم ينزّل التلاتة وياخدهم معاه للجهاز الجديد.
    """
    import json
    import subprocess
    import time

    frappe.only_for(("System Manager", "Administrator"))

    bench_path = frappe.utils.get_bench_path()
    site = frappe.local.site
    bench = os.path.join(bench_path, "env", "bin", "bench")
    if not os.path.exists(bench):
        bench = "bench"

    args = [bench, "--site", site, "backup"]
    if str(with_files) in ("1", "true", "True", "yes"):
        args.append("--with-files")

    started = time.time()
    try:
        proc = subprocess.run(
            args,
            cwd=bench_path,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=900,
        )
    except subprocess.TimeoutExpired:
        frappe.throw("النسخة علّقت أكتر من ١٥ دقيقة — شوف لوج السيرفر")

    out = (proc.stdout or "") + (proc.stderr or "")
    if proc.returncode != 0:
        frappe.throw("النسخة فشلت (كود %s): %s" % (proc.returncode, out[-800:]))

    files = []
    try:
        base = _backups_dir()
        for name in sorted(os.listdir(base)):
            path = os.path.join(base, name)
            try:
                if os.path.getmtime(path) < (started - 5):
                    continue
                files.append(
                    {
                        "name": name,
                        "size": os.path.getsize(path),
                        "url": "/api/method/restore_app.api.download_backup?filename=" + name,
                    }
                )
            except OSError:
                continue
    except OSError:
        pass

    if not any(f["name"].endswith("-database.sql.gz") for f in files):
        frappe.throw("النسخة خلصت بس مفيش ملف قاعدة بيانات جديد — شوف مجلد backups")
    # site_config_backup.json بيطلع صغير بطبيعته (~٤٠٠ بايت) — مش علامة على نسخة ناقصة
    tiny = [
        f["name"]
        for f in files
        if f["size"] < 1024 and not f["name"].endswith("-site_config_backup.json")
    ]
    if tiny:
        frappe.throw("فيه ملف نسخة ناقص (أقل من ١ كيلو): %s" % "، ".join(tiny))

    try:
        frappe.logger("restore_app").info("take_backup ok: %s" % json.dumps(files))
    except Exception:
        pass
    return {"ok": True, "seconds": round(time.time() - started, 1), "files": files}
