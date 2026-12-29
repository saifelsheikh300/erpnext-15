import gzip
import json
import os
import subprocess
import threading
import time

import frappe
from frappe import _
from frappe.model.document import Document
from frappe.utils import now_datetime


class DatabaseRestore(Document):
    def before_insert(self):
        # بعد الاسترجاع سيريال الاسم ممكن يرجع لورا، فبندوّر على أول اسم فاضي
        # بدل ما يقف بـDuplicate entry.
        if not self.name or frappe.db.exists("Database Restore", self.name):
            self.name = _free_name()


def _free_name():
    used = {row[0] for row in frappe.db.sql("select name from `tabDatabase Restore`")}
    n = 1
    while ("DR-%04d" % n) in used:
        n += 1
    return "DR-%04d" % n


_expected_tables = 0

RESTORE_DISABLED_MSG = (
    "الاسترجاع من الواجهة متوقف على السايت ده (disable_database_restore_ui) — "
    "استخدم bench restore من السيرفر."
)


def _restore_ui_enabled():
    """الزرار شغال. الاسترجاع آمن بالتصميم: قاعدة جديدة + نسخة من site_config
    + رجوع تلقائي + تحقق قبل التبديل. لو احتاجنا نقفله مؤقتًا على سايت معيّن،
    حط disable_database_restore_ui = true في site_config."""
    try:
        return not bool(frappe.conf.get("disable_database_restore_ui"))
    except Exception:
        return True


def _guard_enabled():
    if not _restore_ui_enabled():
        frappe.throw(_(RESTORE_DISABLED_MSG), title=_("الاسترجاع معطّل"))


@frappe.whitelist()
def enqueue_restore(docname):
    """بيتنادى من زرار «ابدأ الاسترجاع» في الفورم."""
    _guard_enabled()
    doc = frappe.get_doc("Database Restore", docname)
    if not frappe.has_permission("Database Restore", "write", doc=doc):
        frappe.throw(_("مش مسموح لك تعمل استرجاع."))
    if doc.status == "جاري":
        frappe.throw(_("فيه استرجاع شغال بالفعل. استنى لما يخلص."))

    # كل محاولة بتبدأ من صفحة نضيفة
    doc.db_set("status", "قيد الانتظار", update_modified=False)
    doc.db_set("log", "", update_modified=False)
    doc.db_set("reason", "", update_modified=False)
    doc.db_set("started_on", None, update_modified=False)
    doc.db_set("finished_on", None, update_modified=False)
    frappe.db.commit()

    # بنشغّلها في thread منفصل: مش معتمدين على الـworker ولا على Redis queue،
    # والطلب بيرجع فورًا والحالة بتبقى «جاري» في نفس اللحظة.
    try:
        doc.db_set("status", "جاري", update_modified=False)
        frappe.db.commit()
        _start_restore_thread(doc.name)
    except Exception:
        frappe.log_error(frappe.get_traceback(), "Database Restore: start failed")
        msg = "تعذر بدء الاسترجاع — جرّب تاني، ولو اتكرر راجع اللوج"
        doc.db_set("status", "فشل", update_modified=False)
        doc.db_set("reason", msg, update_modified=False)
        frappe.db.commit()
        frappe.throw(_(msg))
    return doc.name


def _start_watchdog(docname, site, sites_path, minutes=None):
    """لو الاسترجاع فضل «جاري» أكتر من ١٥ دقيقة، بيقفل المحاولة ويرجّع الإعدادات."""
    if minutes is None:
        minutes = STUCK_MINUTES

    def watch():
        started = time.time()
        try:
            frappe.init(site=site, sites_path=sites_path)
            frappe.connect()
        except Exception:
            return
        try:
            while time.time() - started < minutes * 60 + 120:
                time.sleep(30)
                try:
                    frappe.db.rollback()
                    status = frappe.db.get_value("Database Restore", docname, "status")
                except Exception:
                    status = None
                if status and status != "جاري":
                    return
                if time.time() - started >= minutes * 60:
                    try:
                        frappe.db.set_value(
                            "Database Restore",
                            docname,
                            {
                                "status": "فشل",
                                "reason": "الاسترجاع عدّى %d دقيقة من غير نتيجة — اتقفل ورجّعت إعدادات السايت" % minutes,
                            },
                        )
                        frappe.db.commit()
                    except Exception:
                        pass
                    recover_if_stuck()
                    return
        finally:
            try:
                frappe.destroy()
            except Exception:
                pass

    thread = threading.Thread(target=watch, name="db-restore-watch-%s" % docname, daemon=True)
    thread.start()
    return thread


def _start_restore_thread(docname):
    """بيشغّل الاسترجاع في thread مستقل باتصاله الخاص — بيرجع فورًا."""
    site = frappe.local.site
    sites_path = frappe.local.sites_path

    def runner():
        try:
            frappe.init(site=site, sites_path=sites_path)
            frappe.connect()
            run_restore(docname)
        except Exception:
            tb = frappe.get_traceback()
            try:
                frappe.log_error(tb, "Database Restore thread")
            except Exception:
                pass
            try:
                frappe.db.rollback()
                last = [ln for ln in tb.strip().splitlines() if ln.strip()][-1][:300]
                frappe.db.set_value(
                    "Database Restore",
                    docname,
                    {"status": "فشل", "reason": "الاسترجاع اتوقف: %s" % last},
                )
                frappe.db.commit()
                recover_if_stuck()
            except Exception:
                pass
        finally:
            try:
                frappe.destroy()
            except Exception:
                pass

    thread = threading.Thread(target=runner, name="db-restore-%s" % docname)
    thread.daemon = False
    thread.start()
    return thread


def _next_name(offset=0):
    """أول رقم فاضي بعد أكبر رقم موجود. بعد الاسترجاع سيريال الاسم بيرجع لورا،
    فالاعتماد على السيريال لوحده بيضرب Duplicate entry."""
    try:
        row = frappe.db.sql(
            "select max(cast(substring(name, 4) as unsigned)) from `tabDatabase Restore`"
        )
        biggest = int(row[0][0] or 0) if row else 0
    except Exception:
        biggest = 0
    return "DR-%04d" % (biggest + 1 + offset)


@frappe.whitelist()
def start_restore(database_file, public_files=None, private_files=None):
    """يعمل الطلب ويبدأ الاسترجاع في خطوة واحدة (للسطر أوامر أو أي أداة خارجية)."""
    _guard_enabled()
    doc = None
    for offset in range(50):
        doc = frappe.get_doc({
            "doctype": "Database Restore",
            "database_file": database_file,
            "public_files": public_files,
            "private_files": private_files,
        })
        try:
            doc.insert(ignore_permissions=True, set_name=_next_name(offset))
            break
        except frappe.DuplicateEntryError:
            frappe.db.rollback()
            doc = None
    if doc is None:
        frappe.throw(_("مش قادر أعمل طلب استرجاع جديد — فيه تعارض في الاسم، جرّب تاني."))
    frappe.db.commit()
    enqueue_restore(doc.name)
    return doc.name


def _bench(bench_path):
    candidate = os.path.join(bench_path, "env", "bin", "bench")
    return candidate if os.path.exists(candidate) else "bench"


def _root_password_candidates(bench_path):
    """كل باسوردات root المحتملة، بالترتيب، مع وصف مصدر كل واحد."""
    found = []

    def add(label, pw):
        if pw is None:
            return
        for _label, _pw in found:
            if _pw == pw:
                return
        found.append((label, pw))

    add("MARIADB_ROOT_PASSWORD", os.environ.get("MARIADB_ROOT_PASSWORD"))
    path = os.path.join(bench_path, "sites", "common_site_config.json")
    try:
        with open(path) as f:
            add("common_site_config", (json.load(f) or {}).get("root_password"))
    except Exception:
        pass
    try:
        import configparser

        cp = configparser.ConfigParser()
        cp.read("/etc/mysql/debian.cnf")
        if cp.has_section("client") and (cp.get("client", "user", fallback="") or "") == "root":
            add("debian.cnf", cp.get("client", "password", fallback=""))
    except Exception:
        pass
    add("افتراضي root", "root")
    add("بدون باسورد", "")
    return found


def _root_password(bench_path):
    """أول باسورد معروف من غير ما نجرب اتصال (للاستخدام السريع)."""
    for _label, pw in _root_password_candidates(bench_path):
        if pw:
            return pw
    return ""


def _detect_root_password(bench_path):
    """بيجرّب يوصل MariaDB بـ root ويرجّع (الباسورد، مصدره).

    bench v15 مش بيحفظ باسورد root في common_site_config، فمن غيره الزرار
    كان بيفشل على أي سايت عادي. بنجرب كل الاحتمالات المعروفة مرة واحدة.
    """
    try:
        import pymysql
    except Exception:
        pw = _root_password(bench_path)
        return (pw, "common_site_config") if pw else ("", "")

    host = frappe.conf.get("db_host") or "127.0.0.1"
    if host in ("localhost", ""):
        host = "127.0.0.1"
    try:
        port = int(frappe.conf.get("db_port") or 3306)
    except Exception:
        port = 3306
    targets = [{"host": host, "port": port}]
    for sock in ("/run/mysqld/mysqld.sock", "/var/run/mysqld/mysqld.sock", "/tmp/mysql.sock"):
        if os.path.exists(sock):
            targets.append({"unix_socket": sock})

    for label, pw in _root_password_candidates(bench_path):
        for target in targets:
            try:
                conn = pymysql.connect(user="root", password=pw, connect_timeout=4, **target)
                conn.close()
                return pw, label
            except Exception:
                continue
    return "", ""


def _file_path(file_url):
    if not file_url:
        return None
    name = os.path.basename(file_url)
    site_path = os.path.abspath(frappe.utils.get_site_path())
    for sub in ("private/backups", "private/files", "public/files"):
        candidate = os.path.join(site_path, sub, name)
        if os.path.exists(candidate):
            return candidate
    return None


RESTORE_TIMEOUT = 1800  # ٣٠ دقيقة أقصى للاسترجاع نفسه
CMD_TIMEOUT = 900  # ١٥ دقيقة لأي أمر تاني (migrate/backup/...)
STUCK_MINUTES = 15  # لو الحالة فضلت «جاري» أكتر من كده، بتتحول «فشل» تلقائيًا


def _run_streaming(args, bench_path, timeout, on_tick=None):
    """زي _run بس بيطبع تقدم كل ٣٠ ثانية، وبيقتل الأمر لو عدّى المهلة."""
    proc = subprocess.Popen(
        args,
        cwd=bench_path,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    parts = []

    def reader():
        try:
            for line in proc.stdout:
                parts.append(line)
        except Exception:
            pass

    reader_thread = threading.Thread(target=reader, daemon=True)
    reader_thread.start()
    start = time.time()
    last_tick = start
    while proc.poll() is None:
        time.sleep(1)
        now = time.time()
        if on_tick and now - last_tick >= 30:
            last_tick = now
            try:
                on_tick(int(now - start), "".join(parts))
            except Exception:
                pass
        if now - start > timeout:
            proc.kill()
            reader_thread.join(timeout=5)
            raise RuntimeError(
                "الأمر علّق أكتر من %d ثانية واتقتل: %s\n%s"
                % (timeout, " ".join(args), "".join(parts)[-1500:])
            )
    reader_thread.join(timeout=10)
    return proc.returncode, "".join(parts)


def _run(args, bench_path, check=True, timeout=CMD_TIMEOUT):
    """أي أمر خارجي بيتنفّذ من غير إدخال، بمهلة، ولو علّق بيتقتل ويرجع سبب واضح."""
    try:
        proc = subprocess.run(
            args,
            cwd=bench_path,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as exc:
        partial = ""
        for chunk in (exc.stdout, exc.stderr):
            if chunk:
                partial += chunk if isinstance(chunk, str) else chunk.decode("utf-8", "replace")
        raise RuntimeError(
            "الأمر علّق أكتر من %d ثانية واتقتل: %s\n%s"
            % (timeout, " ".join(args), partial[-1500:])
        )
    out = (proc.stdout or "") + (proc.stderr or "")
    if check and proc.returncode != 0:
        raise RuntimeError("فشل الأمر: %s\n%s" % (" ".join(args), out))
    return proc.returncode, out


def _gzip_ok(path):
    """بيفك ضغط الملف بالكامل (مش الهيدر بس) عشان نعرف لو مقطوع أو تالف."""
    try:
        with gzip.open(path, "rb") as f:
            while True:
                if not f.read(4 * 1024 * 1024):
                    break
        return True
    except Exception:
        return False


def _sql_head(path, limit=2 * 1024 * 1024):
    """أول جزء من الـSQL بعد فك الضغط، عشان نتأكد إنه dump فعلاً."""
    with gzip.open(path, "rb") as f:
        return f.read(limit).decode("utf-8", "replace")


REQUIRED_TABLES = ("tabDocType", "tabSingles", "tabUser", "tabCompany", "tabWeb Form")
MIN_TABLES = 300


def _dump_tables(path):
    """بيعدّ جداول الـdump (CREATE TABLE) ويشوف الجداول الأساسية موجودة ولا لأ.
    بيرجع (عدد الجداول، مجموعة أسماء الجداول) أو (None, None) لو الملف مش مقروء."""
    import re

    names = set()
    pattern = re.compile(rb"CREATE TABLE `([^`]+)`")
    try:
        with gzip.open(path, "rb") as f:
            tail = b""
            while True:
                chunk = f.read(4 * 1024 * 1024)
                if not chunk:
                    break
                data = tail + chunk
                for match in pattern.finditer(data):
                    names.add(match.group(1).decode("utf-8", "replace"))
                tail = data[-200:]
        return len(names), names
    except Exception:
        return None, None


def _dump_has_rows(path, table):
    """هل الجدول ده فيه بيانات فعلًا جوه الـdump؟"""
    needle = ("INSERT INTO `%s`" % table).encode()
    try:
        with gzip.open(path, "rb") as f:
            tail = b""
            while True:
                chunk = f.read(4 * 1024 * 1024)
                if not chunk:
                    break
                if needle in tail + chunk:
                    return True
                tail = chunk[-200:]
        return False
    except Exception:
        return False


def _validate_inputs(db_file, pub_file, priv_file):
    """بيرجع سبب الرفض (نص) لو الملف مش صالح، أو None لو كله تمام.
    بيتنادى قبل أي لمس للسايت — مفيش نسخة أمان ولا استرجاع قبل كده."""
    if not _gzip_ok(db_file):
        return "ملف الداتابيز مش gzip سليم (فك الضغط فشل في نص الملف)."
    try:
        head = _sql_head(db_file)
    except Exception as exc:
        return "مش قادر أقرا محتوى ملف الداتابيز: %s" % exc
    low = head.lower()
    if "create table" not in low and "insert into" not in low:
        return "محتوى الملف مش SQL dump (مفيش CREATE TABLE ولا INSERT INTO)."
    if "tabdoctype" not in low and "tabitem" not in low and "tabsingles" not in low:
        return "الملف مش نسخة ERPNext (مفيش أي جدول من جداول ERPNext زي tabItem أو tabDocType)."
    count, names = _dump_tables(db_file)
    if count is not None:
        missing = [t for t in REQUIRED_TABLES if t not in names]
        if missing:
            return "الملف ناقص — مش نسخة كاملة (جداول ناقصة: %s)." % "، ".join(missing)
        if count < MIN_TABLES:
            return "الملف ناقص — مش نسخة كاملة (فيه %s جدول بس، والحد الأدنى %s)." % (
                count,
                MIN_TABLES,
            )
    for label, path in (("ملف المرفقات العامة", pub_file), ("ملف المرفقات الخاصة", priv_file)):
        if not path:
            continue
        code, out = _run(["tar", "-tzf", path], os.path.dirname(path) or ".", check=False)
        if code != 0:
            code, out = _run(["tar", "-tf", path], os.path.dirname(path) or ".", check=False)
        if code != 0:
            msg = " ".join((out or "").split())[:300]
            return "%s مش tarball سليم: %s" % (label, msg or "tar رجع خطأ")
    return None


def _backup_tars(safety_db):
    """ملفات المرفقات اللي اتعملت مع نفس نسخة الأمان (نفس الطابع الزمني)."""
    if not safety_db:
        return (None, None)
    folder = os.path.dirname(safety_db)
    base = os.path.basename(safety_db)
    prefix = base[: -len("-database.sql.gz")] if base.endswith("-database.sql.gz") else base
    pub = os.path.join(folder, prefix + "-files.tar")
    priv = os.path.join(folder, prefix + "-private-files.tar")
    return (pub if os.path.exists(pub) else None, priv if os.path.exists(priv) else None)


def _last_backup_file(bench_path, site):
    folder = os.path.join(bench_path, "sites", site, "private", "backups")
    if not os.path.isdir(folder):
        return None
    files = [os.path.join(folder, f) for f in os.listdir(folder) if f.endswith("-database.sql.gz")]
    if not files:
        return None
    files.sort(key=os.path.getmtime)
    return files[-1]


def _hard_reinit(site, sites_path):
    """بعد الاسترجاع: db_name وباسورد الداتابيز بيتغيّروا على القرص، فلازم نقرا
    site_config من جديد. من غير كده التحقق كان بيقرا القاعدة القديمة ويقول ناقص."""
    try:
        frappe.destroy()
    except Exception:
        pass
    try:
        frappe.init(site=site, sites_path=sites_path)
        frappe.connect()
        return True
    except Exception:
        return False


def _reconnect():
    """بعد الاسترجاع الاتصال القديم بيموت، فبنفتح واحد جديد."""
    try:
        frappe.db.close()
    except Exception:
        pass
    try:
        frappe.db.connect()
        return True
    except Exception:
        return False


NO_ROOT_PASSWORD_MSG = (
    "الاسترجاع محتاج باسورد MariaDB root — من غيره bench بيسأل على الإدخال ويعلّق، "
    "فبوقف قبل أي لمس بدل ما أعلّق. الحل: نفّذ على السيرفر "
    "bench set-config -g root_password <باسورد root> أو حط MARIADB_ROOT_PASSWORD. "
    "ملاحظة: لو root بيدخل بدون باسورد، لازم تحدد له باسورد الأول — bench مش بيقبل الفاضي."
)


class RootPasswordMissing(Exception):
    """الاسترجاع محتاج باسورد root ومش موجود في الإعدادات."""


def _looks_like_password_prompt(out):
    text = (out or "").lower()
    return "root password" in text or "password:" in text


def _restore(bench, bench_path, base_args, root_pw, on_tick=None):
    """بيجرّب تمرير باسورد root، ولو مش موجود بيجرّب من غير باسورد (unix_socket).

    لو bench وقف يسأل على الباسورد، بنرمي استثناء برسالة واضحة بدل ما نسيب
    العملية تعلّق أو تفشل بسبب غامض.
    """
    if not root_pw:
        # ممنوع نشغل bench من غير الباسورد: بيسأل على الإدخال ويعلّق.
        raise RootPasswordMissing(NO_ROOT_PASSWORD_MSG)
    code, out = _run_streaming(
        [bench] + base_args + ["--mariadb-root-password", root_pw],
        bench_path,
        RESTORE_TIMEOUT,
        on_tick=on_tick,
    )
    if code != 0 and "No such option" in out:
        code, out = _run_streaming(
            [bench] + base_args + ["--db-root-password", root_pw],
            bench_path,
            RESTORE_TIMEOUT,
            on_tick=on_tick,
        )
    if code != 0 and _looks_like_password_prompt(out):
        raise RootPasswordMissing(NO_ROOT_PASSWORD_MSG)
    return code, out


def _persist(doc):
    """بيكتب الحالة في الداتابيز. بعد الاسترجاع الصف ممكن يكون اختفى (النسخة أقدم
    من الطلب)، فبنكتبه من جديد بنفس الاسم بدل ما نرمي خطأ."""
    values = {
        "log": doc.log,
        "status": doc.status,
        "reason": getattr(doc, "reason", None) or "",
        "started_on": doc.started_on,
        "finished_on": doc.finished_on,
    }
    try:
        if frappe.db.exists("Database Restore", doc.name):
            frappe.db.set_value("Database Restore", doc.name, values, update_modified=False)
        else:
            fresh = frappe.get_doc({
                "doctype": "Database Restore",
                "database_file": doc.database_file,
                "public_files": doc.public_files,
                "private_files": doc.private_files,
                "status": doc.status,
                "reason": getattr(doc, "reason", None) or "",
                "started_on": doc.started_on,
                "finished_on": doc.finished_on,
                "log": doc.log,
            })
            fresh.insert(ignore_permissions=True, set_name=doc.name)
        frappe.db.commit()
    except Exception:
        frappe.log_error(frappe.get_traceback(), "Database Restore: مش قادر أكتب الحالة")


POST_STEPS_PARTIAL = "الاسترجاع تم، بس الخطوات دي محتاجة تدخل: %s"


@frappe.whitelist()
def apply_arabic():
    """التعريب بعد الاسترجاع: لغة النظام + لغة كل المستخدمين."""
    try:
        frappe.db.set_single_value("System Settings", "language", "ar")
    except Exception:
        pass
    # نضمن إن الصف موجود فعلًا في tabSingles (set_single_value مش دايماً بيعمل صف جديد)
    frappe.db.sql(
        "update `tabSingles` set value='ar' where doctype='System Settings' and field='language'"
    )
    if not frappe.db.sql(
        "select value from `tabSingles` where doctype='System Settings' and field='language'"
    ):
        frappe.db.sql(
            "insert into `tabSingles` (doctype, field, value) values ('System Settings', 'language', 'ar')"
        )
    frappe.db.sql("update `tabUser` set language='ar' where ifnull(language,'') <> 'ar'")
    frappe.db.commit()
    return frappe.db.count("User", {"language": "ar"})


@frappe.whitelist()
def verify_after_restore():
    """فحص بعد الاسترجاع: الجداول الأساسية + السايدبار + اللغة."""
    out = {}
    for table in ("tabUser", "tabCompany", "tabSingles", "tabDocType", "tabDatabase Restore"):
        try:
            out[table] = frappe.db.sql("select count(*) from `%s`" % table)[0][0]
        except Exception:
            out[table] = -1
    try:
        out["Integrations.parent_page"] = frappe.db.get_value("Workspace", "Integrations", "parent_page") or ""
    except Exception:
        out["Integrations.parent_page"] = "?"
    try:
        row = frappe.db.sql(
            "select value from `tabSingles` where doctype='System Settings' and field='language'"
        )
        out["language"] = (row[0][0] if row else "") or ""
    except Exception:
        out["language"] = ""
    return out


def _flag_path(site_config_path):
    return site_config_path + ".restoring"


def _set_flag(site_config_path):
    try:
        with open(_flag_path(site_config_path), "w") as f:
            json.dump({"pid": os.getpid(), "ts": time.time()}, f)
            f.flush()
            os.fsync(f.fileno())
    except Exception:
        pass


def _clear_flag(site_config_path):
    try:
        os.remove(_flag_path(site_config_path))
    except Exception:
        pass


def _flag_active(site_config_path):
    """فيه استرجاع شغال دلوقتي؟ العلامة بتحمل PID — لو العملية ماتت بقت ميتة."""
    path = _flag_path(site_config_path)
    try:
        with open(path) as f:
            data = json.load(f) or {}
    except Exception:
        return False
    ts = data.get("ts") or 0
    if time.time() - ts > RESTORE_TIMEOUT:
        return False
    pid = data.get("pid")
    if not pid:
        return True
    try:
        os.kill(int(pid), 0)
    except OSError:
        return False
    except Exception:
        return True
    return True


def recover_if_stuck():
    """لو الاسترجاع اتقطع والموقع فضل شاور على قاعدة مؤقتة، نرجّع db_name الأصلي.

    بيتنادى من after_migrate ومن السكيدولر، وكمان جوه run_restore قبل أي شغل —
    عشان حتى لو العملية اتقتلت في النص، الموقع يرجع لأول فرصة.
    """
    try:
        # خروج سريع: الحالة الطبيعية إن الاسم مش مؤقت
        if "_rst_" not in (frappe.conf.get("db_name") or ""):
            return False
        site_path = frappe.utils.get_site_path()
        conf_path = os.path.join(site_path, "site_config.json")
        # فيه استرجاع شغال دلوقتي؟ سيب الملف في حاله — الاسترجاع هو اللي هيقرر
        if _flag_active(conf_path):
            return False
        marker = conf_path + ".pre-restore"
        conf = _read_site_config(conf_path)
        db = (conf or {}).get("db_name") or ""
        if "_rst_" not in db:
            return False
        original = _read_site_config(marker) or {}
        old_db = original.get("db_name") or ""
        if not old_db or "_rst_" in old_db:
            return False
        _write_site_config(conf_path, conf, old_db)
        try:
            frappe.clear_cache()
        except Exception:
            pass
        try:
            frappe.log_error(
                "الموقع كان شاور على القاعدة المؤقتة %s — رجّعته لـ %s" % (db, old_db),
                "Database Restore recovery",
            )
        except Exception:
            pass
        try:
            os.remove(marker)
        except Exception:
            pass
        return True
    except Exception:
        return False


def _read_site_config(path):
    try:
        with open(path) as f:
            return json.load(f) or {}
    except Exception:
        return {}


def _write_site_config(path, conf, db_name):
    """بيكتب site_config.json كتابة ذرّية (ملف مؤقت + fsync + rename) من غير ما
    يلمس أي مفتاح تاني زي db_password وencryption_key."""
    new_conf = dict(conf or {})
    new_conf["db_name"] = db_name
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(new_conf, f, indent=1, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    try:
        dir_fd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except Exception:
        pass


def _write_marker(site_config_path, conf):
    """علامة الرجوع: الإعدادات الأصلية كاملة، بتتكتب ذرّيًا قبل أي لمس."""
    marker = site_config_path + ".pre-restore"
    tmp = marker + ".tmp"
    with open(tmp, "w") as f:
        json.dump(conf or {}, f, indent=1, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, marker)


def _recover_interrupted_restore(site_config_path):
    """لو الاسترجاع اتقطع في النص (الـworker مات)، site_config ممكن يكون لسه
    بيشاور على القاعدة المؤقتة. الملف .pre-restore هو اللي بيرجّعنا."""
    backup_path = site_config_path + ".pre-restore"
    if not os.path.exists(backup_path):
        return None
    try:
        with open(backup_path) as f:
            saved = json.load(f) or {}
    except Exception:
        return None
    wanted = saved.get("db_name")
    if not wanted:
        return None
    current = _read_site_config(site_config_path)
    if current.get("db_name") == wanted:
        return None
    _write_site_config(site_config_path, current, wanted)
    return wanted


def _temp_db_name(site):
    """اسم قاعدة مؤقتة فريد — الاسترجاع بيتم فيها، والقاعدة الأصلية ما بتتلمسش."""
    import hashlib
    import time

    base = "".join(ch if (ch.isalnum() or ch == "_") else "_" for ch in site)[:24]
    digest = hashlib.sha1(("%s-%s" % (site, time.time())).encode()).hexdigest()[:6]
    return "%s_rst_%s" % (base, digest)


def _verify_restored_db(db_name=None, root_pw=None):
    """يتأكد إن القاعدة المسترجعة فيها الجداول والبيانات — باتصال root مباشر،
    مش من اتصال frappe (عشان ما نعتمدش على حالة العملية الحالية)."""
    if not db_name:
        return False, "مفيش اسم قاعدة للتحقق."
    try:
        conn = _root_conn(root_pw)
    except Exception as exc:
        return False, "مش قادر أفتح اتصال root للتحقق: %s" % exc
    try:
        tables = conn.sql(
            "select count(*) from information_schema.tables where table_schema=%s", (db_name,)
        )[0][0]
    except Exception as exc:
        try:
            conn.close()
        except Exception:
            pass
        return False, "مش قادر أقرأ القاعدة المسترجعة: %s" % exc
    if not tables:
        try:
            conn.close()
        except Exception:
            pass
        return False, "القاعدة المسترجعة فيها 0 جدول."
    lines = ["عدد الجداول في %s: %s" % (db_name, tables)]
    ok = True
    checks = [
        ("tabUser", "المستخدمين", 1),
        ("tabSingles", "إعدادات النظام", 1),
    ]
    if _expect_companies:
        # الشركات مطلوبة بس لو النسخة نفسها فيها شركات
        checks.append(("tabCompany", "الشركات", 1))
    try:
        expected = _expected_tables
    except NameError:
        expected = 0
    if expected and tables < int(expected * 0.95):
        ok = False
        lines.append(
            "القاعدة المسترجعة فيها %s جدول، والمتوقع ~%s من الملف — الاستيراد ناقص."
            % (tables, expected)
        )
    for table, label, minimum in checks:
        try:
            count = conn.sql("select count(*) from `%s`.`%s`" % (db_name, table))[0][0]
            lines.append("%s: %s" % (label, count))
            if count < minimum:
                ok = False
        except Exception:
            lines.append("%s: الجدول مش موجود" % label)
            ok = False
    try:
        conn.close()
    except Exception:
        pass
    return ok, "\n".join(lines)


_expected_tables = 0
_expect_companies = 0


def _root_conn(root_pw):
    from frappe.database.mariadb.setup_db import get_root_connection

    return get_root_connection("root", root_pw)


def _kill_temp_connections(root_pw):
    """بيقتل أي اتصال سايب مفتوح على قاعدة مؤقتة — الاتصالات دي هي اللي بتقفل
    القاعدة وتخلي الاسترجاع اللي بعده يعلّق."""
    killed = 0
    try:
        conn = _root_conn(root_pw)
        try:
            rows = conn.sql(
                "select id, db from information_schema.processlist where db like %s", ("%_rst_%",)
            )
        finally:
            pass
        for row in rows or []:
            try:
                conn.sql("kill %s" % int(row[0]))
                killed += 1
            except Exception:
                pass
        try:
            conn.close()
        except Exception:
            pass
    except Exception:
        return 0
    return killed


def _db_names_like(name, root_pw):
    conn = _root_conn(root_pw)
    try:
        rows = conn.sql("SHOW DATABASES LIKE %s", (name,))
    finally:
        try:
            conn.close()
        except Exception:
            pass
    return [r[0] if isinstance(r, (list, tuple)) else r for r in (rows or [])]


def _drop_temp_db(db_name, root_pw, bench_path):
    """تنظيف القاعدة المؤقتة ومستخدمها بعد فشل الاسترجاع."""
    if not db_name:
        return False, "مفيش قاعدة مؤقتة محتاجة تنظيف."
    errors = []
    try:
        conn = _root_conn(root_pw)
        conn.sql("DROP DATABASE IF EXISTS `%s`" % db_name)
        conn.sql("DROP USER IF EXISTS '%s'@'localhost'" % db_name)
        conn.commit()
        conn.close()
    except Exception as exc:
        errors.append("frappe: %s" % exc)
    try:
        if not _db_names_like(db_name, root_pw):
            return True, "القاعدة المؤقتة %s ومستخدمها اتشالوا." % db_name
        errors.append("لسه موجودة بعد DROP")
    except Exception as exc:
        errors.append("تحقق: %s" % exc)
    # محاولة أخيرة باتصال مباشر
    try:
        import pymysql

        host = frappe.conf.get("db_host") or "127.0.0.1"
        if host in ("localhost", ""):
            host = "127.0.0.1"
        conn = pymysql.connect(
            host=host,
            port=int(frappe.conf.get("db_port") or 3306),
            user="root",
            password=root_pw,
            connect_timeout=5,
        )
        with conn.cursor() as cur:
            cur.execute("DROP DATABASE IF EXISTS `%s`" % db_name)
        conn.commit()
        conn.close()
        if not _db_names_like(db_name, root_pw):
            return True, "القاعدة المؤقتة %s اتشالت (اتصال مباشر)." % db_name
        errors.append("لسه موجودة بعد الاتصال المباشر")
    except Exception as exc:
        errors.append("pymysql: %s" % exc)
    return False, "مقدرتش أشيل القاعدة المؤقتة %s: %s" % (db_name, "؛ ".join(errors))


def run_restore(docname):
    doc = frappe.get_doc("Database Restore", docname)
    if doc.status in ("نجح", "فشل", "الملف غير صالح"):
        return
    if not _restore_ui_enabled():
        doc.db_set("status", "فشل", update_modified=False)
        doc.db_set("reason", RESTORE_DISABLED_MSG[:500], update_modified=False)
        frappe.db.commit()
        return
    if doc.status not in ("قيد الانتظار", "جاري"):
        # سجل قديم اتنادى عليه بالغلط: ما نعملش استرجاع من غير طلب واضح
        return

    bench_path = frappe.utils.get_bench_path()
    site = frappe.local.site
    sites_path = frappe.local.sites_path
    site_config_path = os.path.join(frappe.utils.get_site_path(), "site_config.json")
    bench = _bench(bench_path)
    root_pw, root_src = _detect_root_password(bench_path)
    if root_src and not root_pw:
        # MariaDB بيدخل بدون باسورد، بس bench بيسأل ومبيقبلش الفاضي — بنوقف بسرعة برسالة واضحة
        root_src = ""
        root_pw = ""
    log = []

    def add(text):
        text = text or ""
        if len(text) > 4000:
            text = text[:2000] + "\n...[مختصر]...\n" + text[-1500:]
        log.append(text)

    def flush():
        """نكتب اللوج على طول عشان الشاشة تشوف التقدم بدل ما تقعد من غير أي مخرجات."""
        try:
            doc.log = "\n".join(log)[-60000:]
            _persist(doc)
        except Exception:
            pass

    def save(status=None, reason=None):
        doc.log = "\n".join(log)[-60000:]
        if status:
            doc.status = status
        if reason is not None:
            doc.reason = reason[:500]
        elif status == "نجح":
            # المحاولة اللي عدّت ما ينفعش تفضل شايلة سبب فشل قديم
            doc.reason = ""
        if status in ("نجح", "فشل", "الملف غير صالح"):
            doc.finished_on = now_datetime()
        _persist(doc)

    # ٠) لو محاولة قديمة سابت الموقع على قاعدة مؤقتة، نرجّعه قبل أي حاجة
    if recover_if_stuck():
        log.append("لقيت الموقع شاور على قاعدة مؤقتة من محاولة اتقطعت — رجّعته للأصلية.")

    recovered = _recover_interrupted_restore(site_config_path)
    if recovered:
        frappe.conf.db_name = recovered
        _reconnect()
        log.append("استرجاع سابق اتقطع — رجّعت db_name لـ %s" % recovered)
        try:
            os.remove(site_config_path + ".pre-restore")
        except Exception:
            pass

    doc.db_set("status", "جاري", update_modified=False)
    # كل محاولة بتبدأ من صفحة نضيفة: سبب فشل قديم ما يفضلش معلّق
    doc.db_set("reason", "", update_modified=False)
    doc.reason = ""
    doc.db_set("started_on", now_datetime(), update_modified=False)
    frappe.db.commit()

    db_file = _file_path(doc.database_file)
    pub_file = _file_path(doc.public_files)
    priv_file = _file_path(doc.private_files)

    if not db_file:
        log.append("مش لاقي ملف الداتابيز على السيرفر: %s" % doc.database_file)
        save("فشل", reason="مش لاقي ملف الداتابيز على السيرفر.")
        return

    reason = _validate_inputs(db_file, pub_file, priv_file)
    if reason:
        log.append("الملف غير صالح: " + reason)
        log.append("الموقع ما اتلمسش خالص، ومتعملتش ولا نسخة أمان.")
        save("الملف غير صالح", reason=reason)
        return
    log.append("فحص الملفات: سليم.")

    original_conf = _read_site_config(site_config_path)
    original_db = original_conf.get("db_name")
    temp_db = None

    if not original_db:
        # لو مفيش db_name أصلي، مفيش رجوع آمن ممكن — أوقف قبل أي لمس.
        log.append("site_config.json مفيهوش db_name — أوقفت الاسترجاع.")
        save("فشل", reason="site_config.json مفيهوش db_name، فمفيش رجوع آمن.")
        return

    try:
        log.append("== نسخة أمان من الوضع الحالي ==")
        code, out = _run([bench, "--site", site, "backup", "--with-files"], bench_path, check=False)
        add(out)
        safety = _last_backup_file(bench_path, site)
        log.append("نسخة الأمان: %s" % (safety or "غير معروفة"))

        log.append("باسورد root: %s" % (root_src or "مش موجود"))
        if not root_src:
            # من غير باسورد root مش هنقدر نضمن قاعدة جديدة ولا تنظيف — بنوقف قبل أي لمس.
            log.append(NO_ROOT_PASSWORD_MSG)
            save("فشل", reason=NO_ROOT_PASSWORD_MSG)
            return

        # أي اتصال سايب على قاعدة مؤقتة قديمة بيقفلها ويعلّق اللي بعده — بنقتله
        killed = _kill_temp_connections(root_pw)
        if killed:
            log.append("قفلت %s اتصال قديم على قواعد مؤقتة." % killed)

        # القاعدة الأصلية ما بتتلمسش خالص: بنسترجع في قاعدة جديدة تمامًا.
        temp_db = _temp_db_name(site)
        log.append("القاعدة المؤقتة: %s (القاعدة الأصلية %s مش هتتلمس)" % (temp_db, original_db))
        # علامة الرجوع: الإعدادات الأصلية كاملة قبل أي حاجة
        _write_marker(site_config_path, original_conf)
        _set_flag(site_config_path)

        # لازم نكتب الاسم المؤقت في site_config قبل bench restore:
        # _new_site جوه frappe بيعمل frappe.init (بيقرا الملف) وبعدها setup_database(force)
        # بيعمل DROP على frappe.conf.db_name — فلو الملف لسه على القاعدة الأصلية، الأصلية بتتمسح.
        # (ده بالظبط اللي مسح قاعدة سيف الصبح). فبنكتب المؤقت الأول، وبأي فشل بنرجّع الأصلي فورًا.
        _write_site_config(site_config_path, original_conf, temp_db)
        frappe.conf.db_name = temp_db

        log.append("\n== الاسترجاع ==")
        flush()
        args = ["--site", site, "restore", db_file, "--force"]
        if pub_file:
            args += ["--with-public-files", pub_file]
        if priv_file:
            args += ["--with-private-files", priv_file]
        log.append("$ " + " ".join([bench] + args))
        _start_watchdog(doc.name, site, sites_path)

        def tick(secs, out):
            last_line = ""
            for line in reversed((out or "").strip().splitlines()):
                if line.strip():
                    last_line = line.strip()[:120]
                    break
            log.append("… الاستيراد شغال (%d ثانية) %s" % (secs, last_line))
            flush()

        code, out = _restore(bench, bench_path, args, root_pw, on_tick=tick)
        add(out)
        flush()
        # bench بيكتب site_config بنفسه أثناء الاسترجاع (اسم القاعدة + باسورد جديد).
        # بناخد نسخة منه، وبأي فشل بنرجّع الأصلي فورًا.
        mid_conf = _read_site_config(site_config_path)
        if code != 0:
            _write_site_config(site_config_path, original_conf, original_db)
            _hard_reinit(site, sites_path)
            raise RuntimeError("الاسترجاع رجع كود %s" % code)

        global _expected_tables, _expect_companies
        _expected_tables = 0
        _expect_companies = 0
        try:
            _count, _names = _dump_tables(db_file)
            _expected_tables = _count or 0
            _expect_companies = 1 if _dump_has_rows(db_file, "tabCompany") else 0
            log.append("جداول الملف: %s" % _expected_tables)
        except Exception:
            pass

        log.append("\n== تحقق من القاعدة المسترجعة ==")
        verified, detail = _verify_restored_db(temp_db, root_pw)
        add(detail)
        if not verified:
            # نرجّع الإعدادات الأصلية قبل ما نرمي الخطأ
            _write_site_config(site_config_path, original_conf, original_db)
            _hard_reinit(site, sites_path)
            raise RuntimeError("التحقق فشل — القاعدة المسترجعة ناقصة، مش بنبدّل.")

        # التبديل النهائي: بنثبّت الاسم المؤقت + باسورد القاعدة الجديدة اللي bench كتبها،
        # كتابة ذرّية، وبعدها نعيد قراءة الإعدادات
        switch_conf = dict(mid_conf or {})
        if not switch_conf.get("db_password"):
            switch_conf = dict(original_conf)
        _write_site_config(site_config_path, switch_conf, temp_db)
        _hard_reinit(site, sites_path)
        log.append("\n== التبديل ==")
        log.append("db_name بقى %s. القاعدة القديمة (%s) زي ما هي على السيرفر." % (temp_db, original_db))

        log.append("\n== الخطوات بعد الاسترجاع ==")
        failed = []

        def step(label, args):
            code, out = _run([bench, "--site", site] + args, bench_path, check=False)
            good = code == 0
            log.append(("[\u2714] " if good else "[\u2716] ") + label)
            if not good:
                add(out[-1200:])
                failed.append(label)
            flush()
            return good

        step("migrate (بناء الجداول الناقصة زي tabDatabase Restore)", ["migrate"])
        if os.path.isdir(os.path.join(bench_path, "apps", "eo_bridge")):
            step("ترتيب السايدبار (eo_bridge.setup.run)", ["execute", "eo_bridge.setup.run"])
        else:
            log.append("[—] ترتيب السايدبار: تطبيق eo_bridge مش موجود على السيرفر — متخطى")
        step("بناء ملفات الترجمة العربية", ["compile-po-to-mo", "--locale", "ar"])
        step("لغة السايت = ar", ["set-config", "lang", "ar"])
        step(
            "لغة النظام وكل المستخدمين = ar",
            [
                "execute",
                "restore_app.restore_app.doctype.database_restore.database_restore.apply_arabic",
            ],
        )
        step("مسح الكاش", ["clear-cache"])
        # تأكيد التعريب من نفس العملية كمان (لو bench execute كتب في اتصال تاني)
        try:
            apply_arabic()
        except Exception:
            add(frappe.get_traceback())

        log.append("\n== تحقق بعد الاسترجاع ==")
        try:
            checks = verify_after_restore()
            log.append(json.dumps(checks, ensure_ascii=False))
            if checks.get("tabUser", -1) <= 0:
                failed.append("جدول المستخدمين فاضي أو ناقص")
            if _expect_companies and checks.get("tabCompany", -1) <= 0:
                failed.append("جدول الشركات فاضي أو ناقص")
            if checks.get("tabDatabase Restore", -1) < 0:
                failed.append("جدول Database Restore لسه مش موجود (محتاج migrate)")
            if (checks.get("Integrations.parent_page") or "") != "":
                failed.append("السايدبار: Integrations.parent_page = %r" % checks.get("Integrations.parent_page"))
            if (checks.get("language") or "") != "ar":
                failed.append("لغة النظام مش ar")
        except Exception:
            add(frappe.get_traceback())
            failed.append("التحقق بعد الاسترجاع فشل")

        try:
            os.remove(site_config_path + ".pre-restore")
        except Exception:
            pass
        _clear_flag(site_config_path)

        if failed:
            log.append("\nالاسترجاع تم، بس الخطوات دي محتاجة تدخل: " + "، ".join(failed))
            save("نجح مع ملاحظات", reason=POST_STEPS_PARTIAL % "، ".join(failed))
        else:
            log.append("\nخلص بنجاح — كل الخطوات عدّت.")
            save("نجح")
    except Exception:
        add("\nخطأ:\n" + frappe.get_traceback())
        log.append("\n== رجوع لإعدادات السايت الأصلية ==")
        try:
            _write_site_config(site_config_path, original_conf, original_db)
            frappe.conf.db_name = original_db
            _hard_reinit(site, sites_path)
            _run([bench, "--site", site, "clear-cache"], bench_path, check=False)
            log.append("site_config رجع زي ما كان: db_name = %s" % original_db)
        except Exception:
            add("مقدرتش أرجّع site_config:\n" + frappe.get_traceback())
        try:
            os.remove(site_config_path + ".pre-restore")
        except Exception:
            pass
        _clear_flag(site_config_path)
        reason_tail = ""
        if temp_db:
            _kill_temp_connections(root_pw)
            dropped, msg = _drop_temp_db(temp_db, root_pw, bench_path)
            log.append(msg)
            if dropped:
                reason_tail = " والقاعدة المؤقتة اتشالت."
            else:
                reason_tail = " بس القاعدة المؤقتة (%s) لسه موجودة — محتاجة تتحذف يدوي." % temp_db
        try:
            save(
                "فشل",
                reason="الاسترجاع فشل — السايت رجع لقاعدته الأصلية (%s).%s"
                % (original_db, reason_tail),
            )
        except Exception:
            pass
