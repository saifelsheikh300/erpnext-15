import fcntl
import gzip
import json
import os
import re
import signal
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

    site_config_path = os.path.join(frappe.utils.get_site_path(), "site_config.json")
    if _flag_active(site_config_path):
        frappe.throw(_("فيه استرجاع شغال بالفعل على السايت ده. استنى لما يخلص."))

    # كل محاولة بتبدأ من صفحة نضيفة في حالة «قيد الانتظار» — من غير لمس site_config.json
    doc.db_set("status", "قيد الانتظار", update_modified=False)
    doc.db_set("log", "", update_modified=False)
    doc.db_set("reason", "", update_modified=False)
    doc.db_set("started_on", None, update_modified=False)
    doc.db_set("finished_on", None, update_modified=False)
    frappe.db.commit()

    # بنشغّل الاسترجاع جوه خيط داخل خدمة الموقع (من غير RQ worker)، وبنستنى تأكيد
    # إنه بدأ فعليًا خلال ثواني؛ لو فشل يبدأ، بنقلب الحالة «فشل» فورًا والسايت يفضل سليم.
    try:
        started_event = threading.Event()
        startup_error = []
        _start_restore_thread(doc.name, started_event=started_event, startup_error=startup_error)
        if not started_event.wait(timeout=10.0):
            raise RuntimeError(
                startup_error[0] if startup_error else "خيط الاسترجاع مبدأش خلال 5 ثواني."
            )
        if startup_error:
            raise RuntimeError(startup_error[0])
    except Exception as exc:
        frappe.log_error(frappe.get_traceback(), "Database Restore: start failed")
        msg = "تعذر بدء الاسترجاع — %s" % (str(exc) or "جرّب تاني، ولو اتكرر راجع اللوج")
        msg = msg[:500]
        doc.db_set("status", "فشل", update_modified=False)
        doc.db_set("reason", msg, update_modified=False)
        doc.db_set("finished_on", now_datetime(), update_modified=False)
        frappe.db.commit()
        frappe.throw(_(msg))
    return doc.name


def _start_restore_thread(docname, started_event=None, startup_error=None):
    """بيشغّل الاسترجاع في thread مستقل باتصاله الخاص."""
    site = frappe.local.site
    sites_path = frappe.local.sites_path

    def runner():
        connected = False
        try:
            frappe.init(site=site, sites_path=sites_path)
            frappe.connect()
            connected = True
            run_restore(docname, started_event=started_event)
        except Exception as exc:
            tb = frappe.get_traceback()
            if startup_error is not None and (started_event is None or not started_event.is_set()):
                startup_error.append(str(exc) or "فشل بدء خيط الاسترجاع")
            if started_event is not None:
                started_event.set()
            try:
                if connected:
                    frappe.log_error(tb, "Database Restore thread")
            except Exception:
                pass
            try:
                if connected:
                    frappe.db.rollback()
                    last = [ln for ln in tb.strip().splitlines() if ln.strip()][-1][:300]
                    frappe.db.set_value(
                        "Database Restore",
                        docname,
                        {
                            "status": "فشل",
                            "reason": "الاسترجاع اتوقف: %s" % last,
                            "finished_on": now_datetime(),
                        },
                    )
                    frappe.db.commit()
                recover_if_stuck(site=site, sites_path=sites_path)
            except Exception:
                pass
        finally:
            if started_event is not None:
                started_event.set()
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


def _db_host_port(conf=None):
    try:
        conf = conf or getattr(frappe, "conf", None) or {}
    except Exception:
        conf = conf or {}
    host = conf.get("db_host") or "127.0.0.1"
    if host in ("localhost", ""):
        host = "127.0.0.1"
    try:
        port = int(conf.get("db_port") or 3306)
    except Exception:
        port = 3306
    return host, port


def _connection_targets(conf=None):
    host, port = _db_host_port(conf)
    targets = [{"host": host, "port": port}]
    for sock in ("/run/mysqld/mysqld.sock", "/var/run/mysqld/mysqld.sock", "/tmp/mysql.sock"):
        if os.path.exists(sock):
            targets.append({"unix_socket": sock})
    return targets


def _raw_root_conn(root_pw, conf=None, autocommit=True):
    """اتصال pymysql مباشر بصلاحية root — يشتغل حتى لو frappe.db مش متصل."""
    import pymysql

    last_exc = None
    for target in _connection_targets(conf):
        try:
            return pymysql.connect(
                user="root",
                password=root_pw or "",
                connect_timeout=5,
                autocommit=autocommit,
                **target,
            )
        except Exception as exc:
            last_exc = exc
    raise RuntimeError("تعذر الاتصال بـ MariaDB بصلاحية root: %s" % last_exc)


def _detect_root_password(bench_path):
    """بيجرّب يوصل MariaDB بـ root ويرجّع (الباسورد، مصدره)."""
    try:
        import pymysql
    except Exception:
        pw = _root_password(bench_path)
        return (pw, "common_site_config") if pw else ("", "")

    targets = _connection_targets()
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
    site_path = os.path.realpath(frappe.utils.get_site_path())
    raw = str(file_url).strip()
    candidates = []
    if raw.startswith("/private/files/"):
        rel = raw[len("/private/files/") :].lstrip("/")
        candidates.append(os.path.join(site_path, "private", "files", rel))
    elif raw.startswith("/files/"):
        rel = raw[len("/files/") :].lstrip("/")
        candidates.append(os.path.join(site_path, "public", "files", rel))
    name = os.path.basename(raw)
    for sub in ("private/files", "public/files", "private/backups"):
        candidates.append(os.path.join(site_path, sub, name))
    for cand in candidates:
        real = os.path.realpath(cand)
        if not (real == site_path or real.startswith(site_path + os.sep)):
            continue
        if os.path.isfile(real):
            return real
    return None


RESTORE_TIMEOUT = 1800  # ٣٠ دقيقة أقصى في حالة وجود عملية معلقة
CMD_TIMEOUT = 900  # ١٥ دقيقة لأي أمر تاني (migrate/backup/...)
STUCK_MINUTES = 15  # لو الحالة فضلت «جاري» أكتر من كده، الـwatchdog بيقتل العملية ويرجّع الإعدادات


def _is_bench_process(pid):
    if not pid:
        return False
    try:
        with open("/proc/%d/cmdline" % int(pid), "rb") as f:
            cmdline = f.read().replace(b"\x00", b" ").decode("utf-8", "replace")
        return "bench" in cmdline
    except OSError:
        return False


def _kill_process_tree(proc):
    if proc is None:
        return
    pid = getattr(proc, "pid", None)
    if pid and _is_bench_process(pid):
        try:
            os.killpg(pid, signal.SIGKILL)
            return
        except Exception:
            pass
    try:
        proc.kill()
    except Exception:
        pass


def _run_streaming(
    args,
    bench_path,
    timeout,
    on_tick=None,
    on_spawn=None,
    on_exit=None,
    cancel_event=None,
):
    """زي _run بس بيطبع تقدم كل ٣٠ ثانية، وبيقتل شجرة العملية لو عدّى المهلة أو اتلغى."""
    proc = subprocess.Popen(
        args,
        cwd=bench_path,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
        start_new_session=True,
    )
    if on_spawn:
        try:
            on_spawn(proc)
        except Exception:
            pass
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
    try:
        while proc.poll() is None:
            time.sleep(1)
            now = time.time()
            if on_tick and now - last_tick >= 30:
                last_tick = now
                try:
                    on_tick(int(now - start), "".join(parts))
                except Exception:
                    pass
            if cancel_event is not None and cancel_event.is_set():
                _kill_process_tree(proc)
                reader_thread.join(timeout=5)
                raise RuntimeError(
                    "الاسترجاع اتقفل بواسطة الـwatchdog بعد المهلة.\n%s" % "".join(parts)[-1500:]
                )
            if now - start > timeout:
                _kill_process_tree(proc)
                reader_thread.join(timeout=5)
                raise RuntimeError(
                    "الأمر علّق أكتر من %d ثانية واتقتل: %s\n%s"
                    % (timeout, " ".join(args), "".join(parts)[-1500:])
                )
    finally:
        if proc.poll() is None:
            _kill_process_tree(proc)
        try:
            proc.wait(timeout=5)
        except Exception:
            pass
        if on_exit:
            try:
                on_exit()
            except Exception:
                pass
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


REQUIRED_TABLES = ("tabDocType", "tabSingles", "tabUser", "tabCompany", "tabWeb Form")
MIN_TABLES = 300
MAX_INSPECT_BYTES = 1024 * 1024 * 1024  # ١ جيجا مفكوكة — نسخة متجر حقيقي بتعدي الفحص كله
MIN_SAFETY_BACKUP_BYTES = 64 * 1024  # أقل من كده يبقى ستَب ناقص مش نسخة


def _inspect_sql_gz(path, on_progress=None):
    """فحص ملف .sql.gz بحد أقصى ٢٥٦ ميجا مفكوكة (مع إشعار تقدم لو أخد وقت):
    سلامة الـgzip، وجود SQL dump حقيقي، أسماء الجداول، وهل tabCompany فيها صفوف."""
    names = set()
    pattern = re.compile(rb"CREATE TABLE `([^`]+)`")
    has_create = False
    has_insert = False
    has_company_rows = False
    company_needle = b"INSERT INTO `tabCompany`"
    tail = b""
    total_read = 0
    capped = False
    last_tick = time.time()
    try:
        with gzip.open(path, "rb") as f:
            while total_read < MAX_INSPECT_BYTES:
                to_read = min(4 * 1024 * 1024, MAX_INSPECT_BYTES - total_read)
                chunk = f.read(to_read)
                if not chunk:
                    break
                total_read += len(chunk)
                data = tail + chunk
                low = data.lower()
                if not has_create and b"create table" in low:
                    has_create = True
                if not has_insert and b"insert into" in low:
                    has_insert = True
                if not has_company_rows and company_needle in data:
                    has_company_rows = True
                for match in pattern.finditer(data):
                    names.add(match.group(1).decode("utf-8", "replace"))
                tail = data[-256:]
                now = time.time()
                if on_progress and now - last_tick >= 30:
                    last_tick = now
                    on_progress(total_read // (1024 * 1024))
            else:
                if f.read(1):
                    capped = True
    except Exception:
        return False, False, False, 0, set(), False, False
    return True, has_create, has_insert, len(names), names, has_company_rows, capped


def _is_gzip_file(path):
    try:
        with open(path, "rb") as f:
            return f.read(2) == b"\x1f\x8b"
    except Exception:
        return False


def _validate_inputs(db_file, pub_file, priv_file, on_progress=None):
    """بيرجع (سبب الرفض أو None, عدد الجداول المتوقع, هل فيه شركات, هل اتحدّ بـ256MB).
    بيتنادى قبل أي لمس للسايت — مفيش نسخة أمان ولا تعديل على site_config."""
    gzip_ok, has_create, has_insert, count, names, has_company_rows, capped = _inspect_sql_gz(
        db_file, on_progress=on_progress
    )
    if not gzip_ok:
        return "ملف الداتابيز مش gzip سليم (فك الضغط فشل في نص الملف).", 0, False, False
    if not has_create and not has_insert:
        return "محتوى الملف مش SQL dump (مفيش CREATE TABLE ولا INSERT INTO).", 0, False, False
    # الهوية بتتفحص دايمًا — حتى لو الملف أكبر من حد الفحص، لازم نشوف جداول ERPNext
    # في الجزء اللي قريناه. قبل كده كان الفحص كله بيتخطى للملفات الكبيرة، يعني نسخة
    # ٣٠٠ ميجا كانت بتعدي بـ«gzip فتح» وخلاص.
    if not ({"tabDocType", "tabItem", "tabSingles", "tabUser"} & names):
        return (
            "الملف مش نسخة ERPNext (مفيش أي جدول من جداول ERPNext زي tabItem أو tabDocType).",
            0,
            False,
            False,
        )
    if not capped:
        missing = [t for t in REQUIRED_TABLES if t not in names]
        if missing:
            return "الملف ناقص — مش نسخة كاملة (جداول ناقصة: %s)." % "، ".join(missing), 0, False, False
        if count < MIN_TABLES:
            return (
                "الملف ناقص — مش نسخة كاملة (فيه %s جدول بس، والحد الأدنى %s)." % (count, MIN_TABLES),
                0,
                False,
                False,
            )
    for label, path in (("ملف المرفقات العامة", pub_file), ("ملف المرفقات الخاصة", priv_file)):
        if not path:
            continue
        tar_flag = "-tzf" if _is_gzip_file(path) else "-tf"
        code, out = _run(["tar", tar_flag, path], os.path.dirname(path) or ".", check=False)
        if code != 0:
            msg = " ".join((out or "").split())[:300]
            return "%s مش tarball سليم: %s" % (label, msg or "tar رجع خطأ"), 0, False, False
    return None, (0 if capped else count), has_company_rows, capped


def _last_backup_file(bench_path, site):
    folder = os.path.join(bench_path, "sites", site, "private", "backups")
    if not os.path.isdir(folder):
        return None
    files = [os.path.join(folder, f) for f in os.listdir(folder) if f.endswith("-database.sql.gz")]
    if not files:
        return None
    files.sort(key=os.path.getmtime)
    return files[-1]


def _verify_safety_backup(bench_path, site, started_at):
    """نسخة الأمان لازم تكون (١) جديدة من النسخة دي بالظبط، (٢) مش ستَب صغير،
    (٣) gzip سليم فيه SQL dump وجداول المستخدمين. من غير كده مفيش شبكة أمان،
    فبنوقف قبل أي لمس للداتا."""
    path = _last_backup_file(bench_path, site)
    if not path:
        return None, "مفيش أي ملف نسخة أمان في مجلد backups بعد ما نادينا النسخة."
    try:
        age_ok = os.path.getmtime(path) >= (started_at - 5)
        size = os.path.getsize(path)
    except OSError as exc:
        return path, "مش قادر أقرا ملف نسخة الأمان: %s" % exc
    if not age_ok:
        return path, "أحدث ملف نسخة أقدم من النسخة اللي طلبناها — يعني النسخة ما اتعملتش."
    if size < MIN_SAFETY_BACKUP_BYTES:
        return path, "ملف نسخة الأمان %s بايت بس (ستَب ناقص، مش نسخة)." % size
    gzip_ok, has_create, has_insert, count, names, has_company, capped = _inspect_sql_gz(path)
    if not gzip_ok:
        return path, "ملف نسخة الأمان مش gzip سليم (اتقطع أو تلف)."
    if not has_create and not has_insert:
        return path, "ملف نسخة الأمان مش SQL dump (مفيش CREATE TABLE ولا INSERT INTO)."
    if not capped and "tabUser" not in names:
        return path, "نسخة الأمان مفيهاش جدول المستخدمين — ناقصة."
    return path, None


def _restart_after_restore(bench, bench_path, log, flush):
    """بعد التبديل، العمليات الشغالة (الويب + workers + socketio) لسه ماسكة الإعدادات
    القديمة. من غير إعادة تشغيل، الموقع بيفضل بيرمي أخطاء لحد ما حد يعملها بإيده.
    بنحاول بالترتيب، ولو كله فشل بنقول الأمر الحرفي اللي يتنفذ."""
    log.append("\n== إعادة تشغيل الخدمة ==")
    flush()
    attempts = [
        ("bench restart", [bench, "restart"]),
        ("sudo -n bench restart", ["sudo", "-n", bench, "restart"]),
        ("sudo -n systemctl restart erpnext", ["sudo", "-n", "systemctl", "restart", "erpnext"]),
    ]
    for label, args in attempts:
        try:
            code, out = _run(args, bench_path, check=False, timeout=180)
        except Exception as exc:
            code, out = 1, str(exc)
        if code == 0:
            log.append("[\u2714] %s" % label)
            flush()
            return True
        log.append("[\u2716] %s (كود %s)" % (label, code))
    log.append(
        "مقدرتش أعيد تشغيل الخدمة من جوه البرنامج. نفّذ على السيرفر: "
        "sudo systemctl restart erpnext"
    )
    flush()
    return False


def _hard_reinit(site, sites_path):
    """بعد تبديل الداتابيز بنعيد قراءة site_config من القرص والاتصال بالقاعدة الجديدة."""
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
    """إعادة الاتصال بنفس الإعدادات الحالية."""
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


def _restore(
    bench,
    bench_path,
    base_args,
    root_pw,
    timeout,
    on_tick=None,
    on_spawn=None,
    on_exit=None,
    cancel_event=None,
):
    if not root_pw:
        raise RootPasswordMissing(NO_ROOT_PASSWORD_MSG)
    code, out = _run_streaming(
        [bench] + base_args + ["--mariadb-root-password", root_pw],
        bench_path,
        timeout,
        on_tick=on_tick,
        on_spawn=on_spawn,
        on_exit=on_exit,
        cancel_event=cancel_event,
    )
    if code != 0 and "No such option" in out:
        code, out = _run_streaming(
            [bench] + base_args + ["--db-root-password", root_pw],
            bench_path,
            timeout,
            on_tick=on_tick,
            on_spawn=on_spawn,
            on_exit=on_exit,
            cancel_event=cancel_event,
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
        try:
            frappe.log_error(frappe.get_traceback(), "Database Restore: مش قادر أكتب الحالة")
        except Exception:
            pass


POST_STEPS_PARTIAL = "الاسترجاع تم، بس الخطوات دي محتاجة تدخل: %s"


@frappe.whitelist()
def apply_arabic():
    """التعريب بعد الاسترجاع: لغة النظام + لغة كل المستخدمين."""
    try:
        frappe.db.set_single_value("System Settings", "language", "ar")
    except Exception:
        pass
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


def _fsync_dir(path):
    try:
        dir_fd = os.open(os.path.dirname(os.path.abspath(path)) or ".", os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except Exception:
        pass


def _atomic_write_bytes(path, raw_bytes):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "wb") as f:
        f.write(raw_bytes)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    _fsync_dir(path)


def _atomic_write_json(path, data):
    raw = json.dumps(data or {}, indent=1, sort_keys=True).encode("utf-8")
    _atomic_write_bytes(path, raw)


def _flag_path(site_config_path):
    return site_config_path + ".restoring"


def _read_flag(site_config_path):
    try:
        with open(_flag_path(site_config_path)) as f:
            return json.load(f) or {}
    except Exception:
        return {}


def _set_flag(site_config_path, extra=None):
    data = {"pid": os.getpid(), "ts": time.time()}
    if extra:
        data.update(extra)
    try:
        _atomic_write_json(_flag_path(site_config_path), data)
    except Exception:
        pass


def _clear_flag(site_config_path):
    try:
        os.remove(_flag_path(site_config_path))
    except Exception:
        pass


def _pid_alive(pid):
    if not pid:
        return False
    try:
        pid_int = int(pid)
    except Exception:
        return False
    if pid_int <= 0:
        return False
    try:
        os.kill(pid_int, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    try:
        with open("/proc/%d/stat" % pid_int) as f:
            stat = f.read()
        rparen = stat.rfind(")")
        if rparen != -1 and stat[rparen + 2 : rparen + 3] == "Z":
            return False
    except OSError:
        pass
    return True


def _flag_active(site_config_path):
    """فيه استرجاع شغال دلوقتي؟ العلامة بتحمل PID — لو العملية ماتت بقت ميتة."""
    data = _read_flag(site_config_path)
    if not data:
        return False
    ts = data.get("ts") or 0
    if time.time() - ts > RESTORE_TIMEOUT:
        return False
    pid = data.get("pid")
    if not pid:
        return False
    return _pid_alive(pid)


def _read_site_config(path):
    try:
        with open(path) as f:
            return json.load(f) or {}
    except Exception:
        return {}


def _write_site_config(path, conf, db_name=None):
    """بيكتب site_config.json كتابة ذرّية (ملف مؤقت + fsync + rename + fsync للدليل)."""
    new_conf = dict(conf or {})
    if db_name is not None:
        new_conf["db_name"] = db_name
    _atomic_write_json(path, new_conf)


def _write_marker(site_config_path):
    """علامة الرجوع: نسخة طبق الأصل بالبايت من site_config.json قبل أي تعديل."""
    marker = site_config_path + ".pre-restore"
    with open(site_config_path, "rb") as f:
        raw = f.read()
    _atomic_write_bytes(marker, raw)


def _restore_from_marker(site_config_path):
    """يرجّع site_config.json بالضبط زي ما كان من .pre-restore (بما فيها db_password وencryption_key)."""
    marker = site_config_path + ".pre-restore"
    if not os.path.exists(marker):
        return None
    try:
        with open(marker, "rb") as f:
            raw = f.read()
        saved = json.loads(raw.decode("utf-8")) or {}
    except Exception:
        return None
    wanted = saved.get("db_name") or ""
    if not wanted or "_rst_" in wanted:
        return None
    _atomic_write_bytes(site_config_path, raw)
    return saved


def _clean_db_name(site):
    base = "".join(ch if (ch.isalnum() or ch == "_") else "_" for ch in (site or ""))
    base = base.strip("_") or "site"
    return base[:48]


def _temp_db_name(site):
    """اسم قاعدة مؤقتة فريد — الاسترجاع بيتم فيها، والقاعدة الأصلية ما بتتلمسش."""
    import hashlib

    base = _clean_db_name(site)[:24]
    digest = hashlib.sha1(("%s-%s-%s" % (site, time.time(), os.getpid())).encode()).hexdigest()[:6]
    return "%s_rst_%s" % (base, digest)


def _unique_backup_db_name(clean_db, root_pw, conf=None):
    ts = time.strftime("%Y%m%d_%H%M%S")
    stem = "%s_bak_%s" % (clean_db[:40], ts)
    cand = stem
    idx = 1
    while _db_names_like(cand, root_pw, conf=conf):
        idx += 1
        cand = "%s_%d" % (stem[:56], idx)
    return cand


def _promotion_path(site_config_path):
    return site_config_path + ".promotion"


def _read_promotion(site_config_path):
    try:
        with open(_promotion_path(site_config_path)) as f:
            return json.load(f) or {}
    except Exception:
        return {}


def _write_promotion(site_config_path, data):
    payload = dict(data or {})
    payload["ts"] = time.time()
    _atomic_write_json(_promotion_path(site_config_path), payload)


def _clear_promotion(site_config_path):
    try:
        os.remove(_promotion_path(site_config_path))
    except Exception:
        pass


def _kill_process_by_pid(pid):
    if not _pid_alive(pid) or not _is_bench_process(pid):
        return
    try:
        os.killpg(int(pid), signal.SIGKILL)
    except Exception:
        try:
            os.kill(int(pid), signal.SIGKILL)
        except Exception:
            pass


def _db_table_count(conn, db_name):
    if not db_name:
        return 0
    try:
        with conn.cursor() as cur:
            cur.execute(
                "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=%s",
                (db_name,),
            )
            row = cur.fetchone()
            return int(row[0]) if row else 0
    except Exception:
        return 0


def _db_has_usable_tables(conn, db_name):
    if _db_table_count(conn, db_name) < 50:
        return False
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT COUNT(*) FROM `%s`.`tabUser`" % db_name)
            users = cur.fetchone()[0]
            cur.execute("SELECT COUNT(*) FROM `%s`.`tabSingles`" % db_name)
            singles = cur.fetchone()[0]
            return users > 0 and singles > 0
    except Exception:
        return False


def recover_if_stuck(site=None, sites_path=None):
    """لو الاسترجاع اتقطع والموقع فضل شاور على قاعدة مؤقتة أو اتقطع أثناء الـpromotion،
    بيقرا .promotion و.pre-restore ويوجّه الموقع لأقرب قاعدة سليمة فيها بيانات،
    ويقتل أي عملية bench معلقة أو اتصالات سايبة، ويشيل القاعدة المؤقتة.
    """
    try:
        if site and sites_path:
            site_path = os.path.join(sites_path, site)
        else:
            site_path = frappe.utils.get_site_path()
            site = site or getattr(frappe.local, "site", None) or os.path.basename(site_path)
            sites_path = sites_path or getattr(frappe.local, "sites_path", None) or os.path.dirname(site_path)

        conf_path = os.path.join(site_path, "site_config.json")
        conf = _read_site_config(conf_path)
        db = (conf or {}).get("db_name") or ""
        promo_exists = os.path.exists(_promotion_path(conf_path))
        if "_rst_" not in db and not promo_exists:
            return False

        # فيه استرجاع شغال دلوقتي؟ سيب الملف في حاله — الاسترجاع هو اللي هيقرر
        if _flag_active(conf_path):
            return False

        flag_data = _read_flag(conf_path)
        sub_pid = flag_data.get("sub_pid")
        if sub_pid and sub_pid != os.getpid():
            _kill_process_by_pid(sub_pid)

        marker = conf_path + ".pre-restore"
        saved = _read_site_config(marker) if os.path.exists(marker) else {}
        base_conf = saved if (saved and saved.get("db_name")) else conf
        promo = _read_promotion(conf_path) if promo_exists else {}

        bench_path = os.path.dirname(os.path.abspath(sites_path))
        root_pw = _root_password(bench_path)
        if not root_pw:
            root_pw, _ = _detect_root_password(bench_path)

        target_db = None
        if promo:
            stage = promo.get("stage") or ""
            p_orig = promo.get("original_db") or base_conf.get("db_name") or ""
            p_clean = promo.get("clean_db") or _clean_db_name(site)
            p_bak = promo.get("backup_db") or ""
            try:
                conn = _raw_root_conn(root_pw, conf=base_conf)
                try:
                    # لو الاسم النضيف فيه جداول كفاية (temp_moved / config_written / نهاية temp_moving) → نوجّه عليه
                    if stage in ("temp_moved", "config_written") or _db_has_usable_tables(conn, p_clean):
                        if _db_has_usable_tables(conn, p_clean):
                            target_db = p_clean
                    # وإلا لو الأصلي فاضي و_bak موجود وفيه بيانات → نوجّه على _bak
                    if not target_db:
                        if p_orig and _db_has_usable_tables(conn, p_orig):
                            target_db = p_orig
                        elif p_bak and _db_has_usable_tables(conn, p_bak):
                            target_db = p_bak
                        elif p_orig and "_rst_" not in p_orig:
                            target_db = p_orig
                    if target_db:
                        with conn.cursor() as cur:
                            db_user = base_conf.get("db_user") or target_db
                            _ensure_db_grants(
                                cur,
                                target_db,
                                db_user,
                                base_conf.get("db_password") or "",
                                conf=base_conf,
                            )
                finally:
                    conn.close()
            except Exception:
                target_db = p_orig if (p_orig and "_rst_" not in p_orig) else None

        if target_db and target_db != base_conf.get("db_name"):
            new_conf = dict(base_conf)
            new_conf["db_name"] = target_db
            _write_site_config(conf_path, new_conf, target_db)
        else:
            restored = _restore_from_marker(conf_path)
            if restored:
                target_db = restored.get("db_name")
            else:
                derived = _clean_db_name(site)
                if not derived or "_rst_" in derived:
                    return False
                target_db = derived
                _write_site_config(conf_path, base_conf, target_db)

        if root_pw or _detect_root_password(bench_path)[0]:
            if not root_pw:
                root_pw, _ = _detect_root_password(bench_path)
            _kill_temp_connections(root_pw, conf=base_conf)
            for cand_temp in {db, flag_data.get("temp_db"), promo.get("temp_db")}:
                if cand_temp and "_rst_" in cand_temp and cand_temp != target_db:
                    _drop_temp_db(cand_temp, root_pw, bench_path, conf=base_conf)

        docname = flag_data.get("docname") or promo.get("docname")
        if docname and target_db and "_rst_" not in target_db:
            _mark_failed_direct(
                base_conf,
                target_db,
                docname,
                "الاسترجاع اتقطع قبل ما يكمل — الموقع رجع تلقائيًا لقاعدة (%s)." % target_db,
            )

        _clear_promotion(conf_path)
        _clear_flag(conf_path)
        try:
            os.remove(marker)
        except Exception:
            pass

        try:
            frappe.conf.db_name = target_db
            frappe.clear_cache()
        except Exception:
            pass
        try:
            if getattr(frappe.local, "db", None):
                _hard_reinit(site, sites_path)
                frappe.log_error(
                    "الموقع كان عالق أثناء الاسترجاع (%s) — رجّعته لـ %s" % (db, target_db),
                    "Database Restore recovery",
                )
        except Exception:
            pass
        return True
    except Exception:
        return False


def _mark_failed_direct(conf, db_name, docname, reason):
    try:
        import pymysql

        for target in _connection_targets(conf):
            try:
                conn = pymysql.connect(
                    user=conf.get("db_user") or db_name,
                    password=conf.get("db_password") or "",
                    database=db_name,
                    connect_timeout=4,
                    autocommit=True,
                    **target,
                )
                with conn.cursor() as cur:
                    cur.execute(
                        "UPDATE `tabDatabase Restore` "
                        "SET status=%s, reason=%s, finished_on=NOW() "
                        "WHERE name=%s AND status IN ('قيد الانتظار', 'جاري')",
                        ("فشل", reason[:500], docname),
                    )
                conn.close()
                return True
            except Exception:
                continue
    except Exception:
        pass
    return False


def _verify_restored_db(db_name=None, root_pw=None, expected_tables=0, expect_companies=False, conf=None):
    """يتأكد إن القاعدة المسترجعة فيها الجداول والبيانات — باتصال root مباشر."""
    if not db_name:
        return False, "مفيش اسم قاعدة للتحقق."
    try:
        conn = _raw_root_conn(root_pw, conf=conf)
    except Exception as exc:
        return False, "مش قادر أفتح اتصال root للتحقق: %s" % exc
    try:
        with conn.cursor() as cur:
            cur.execute(
                "select count(*) from information_schema.tables where table_schema=%s",
                (db_name,),
            )
            tables = cur.fetchone()[0]
            if not tables:
                return False, "القاعدة المسترجعة فيها 0 جدول."
            lines = ["عدد الجداول في %s: %s" % (db_name, tables)]
            ok = True
            checks = [
                ("tabUser", "المستخدمين", 1),
                ("tabSingles", "إعدادات النظام", 1),
            ]
            if expect_companies:
                checks.append(("tabCompany", "الشركات", 1))
            if expected_tables and tables < int(expected_tables * 0.95):
                ok = False
                lines.append(
                    "القاعدة المسترجعة فيها %s جدول، والمتوقع ~%s من الملف — الاستيراد ناقص."
                    % (tables, expected_tables)
                )
            for table, label, minimum in checks:
                try:
                    cur.execute("select count(*) from `%s`.`%s`" % (db_name, table))
                    count = cur.fetchone()[0]
                    lines.append("%s: %s" % (label, count))
                    if count < minimum:
                        ok = False
                except Exception:
                    lines.append("%s: الجدول مش موجود" % label)
                    ok = False
            return ok, "\n".join(lines)
    except Exception as exc:
        return False, "مش قادر أقرأ القاعدة المسترجعة: %s" % exc
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _kill_temp_connections(root_pw, conf=None, target_db=None):
    """بيقتل أي اتصال سايب مفتوح على قواعد _rst_ (أو قاعدة معينة) — مع استثناء الاتصال الحالي."""
    killed = 0
    try:
        conn = _raw_root_conn(root_pw, conf=conf)
        try:
            with conn.cursor() as cur:
                if target_db:
                    cur.execute(
                        "SELECT id FROM information_schema.processlist "
                        "WHERE db=%s AND id <> CONNECTION_ID()",
                        (target_db,),
                    )
                else:
                    cur.execute(
                        "SELECT id FROM information_schema.processlist "
                        "WHERE INSTR(IFNULL(db, ''), '_rst_') > 0 AND id <> CONNECTION_ID()"
                    )
                rows = cur.fetchall()
                for row in rows or []:
                    try:
                        cur.execute("KILL %s" % int(row[0]))
                        killed += 1
                    except Exception:
                        pass
        finally:
            conn.close()
    except Exception:
        return 0
    return killed


def _db_names_like(pattern, root_pw, conf=None):
    conn = _raw_root_conn(root_pw, conf=conf)
    try:
        with conn.cursor() as cur:
            cur.execute("SHOW DATABASES LIKE %s", (pattern,))
            rows = cur.fetchall()
        return [r[0] if isinstance(r, (list, tuple)) else r for r in (rows or [])]
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _drop_user_all_hosts(cur, user_name):
    for host in ("localhost", "%", "127.0.0.1"):
        try:
            cur.execute("DROP USER IF EXISTS %s@%s", (user_name, host))
        except Exception:
            pass


def _drop_temp_db(db_name, root_pw, bench_path, conf=None):
    """تنظيف القاعدة المؤقتة ومستخدمها."""
    if not db_name:
        return False, "مفيش قاعدة مؤقتة محتاجة تنظيف."
    if "_rst_" not in db_name:
        return False, "رفضت حذف %s لأنها مش قاعدة مؤقتة (_rst_)." % db_name
    _kill_temp_connections(root_pw, conf=conf, target_db=db_name)
    errors = []
    try:
        conn = _raw_root_conn(root_pw, conf=conf)
        try:
            with conn.cursor() as cur:
                cur.execute("DROP DATABASE IF EXISTS `%s`" % db_name)
                _drop_user_all_hosts(cur, db_name)
        finally:
            conn.close()
        if not _db_names_like(db_name, root_pw, conf=conf):
            return True, "القاعدة المؤقتة %s ومستخدمها اتشالوا." % db_name
        errors.append("لسه موجودة بعد DROP")
    except Exception as exc:
        errors.append("pymysql: %s" % exc)
    return False, "مقدرتش أشيل القاعدة المؤقتة %s: %s" % (db_name, "؛ ".join(errors))


def _ensure_db_grants(cur, db_name, db_user, db_password, conf=None):
    hosts = ["localhost", "127.0.0.1", "%"]
    extra_host = (conf or {}).get("db_host")
    if extra_host and extra_host not in ("localhost", "127.0.0.1", "%"):
        hosts.append(extra_host)
    for host in hosts:
        cur.execute("CREATE USER IF NOT EXISTS %s@%s IDENTIFIED BY %s", (db_user, host, db_password or ""))
        cur.execute("ALTER USER %s@%s IDENTIFIED BY %s", (db_user, host, db_password or ""))
        cur.execute("GRANT ALL PRIVILEGES ON `%s`.* TO %%s@%%s" % db_name, (db_user, host))
    cur.execute("FLUSH PRIVILEGES")


def _move_db_objects(conn, src_db, dst_db):
    """نقل كل جداول (وviews) من src_db إلى dst_db بـ RENAME TABLE الذرّي في MariaDB."""
    with conn.cursor() as cur:
        cur.execute(
            "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME "
            "FROM information_schema.schemata WHERE schema_name=%s",
            (src_db,),
        )
        schema_row = cur.fetchone()
        charset = (schema_row[0] if schema_row else None) or "utf8mb4"
        collation = (schema_row[1] if schema_row else None) or "utf8mb4_unicode_ci"
        cur.execute(
            "CREATE DATABASE IF NOT EXISTS `%s` CHARACTER SET %s COLLATE %s"
            % (dst_db, charset, collation)
        )
        cur.execute("SET FOREIGN_KEY_CHECKS=0")
        try:
            cur.execute(
                "SELECT table_name, table_type FROM information_schema.tables "
                "WHERE table_schema=%s ORDER BY table_name",
                (src_db,),
            )
            rows = cur.fetchall() or []
            base_tables = [r[0] for r in rows if r[1] != "VIEW"]
            views = [r[0] for r in rows if r[1] == "VIEW"]
            if base_tables:
                pairs = ", ".join("`%s`.`%s` TO `%s`.`%s`" % (src_db, t, dst_db, t) for t in base_tables)
                cur.execute("RENAME TABLE " + pairs)
            for v in views:
                cur.execute("SHOW CREATE VIEW `%s`.`%s`" % (src_db, v))
                create_sql = cur.fetchone()[1]
                create_sql = create_sql.replace("`%s`." % src_db, "`%s`." % dst_db)
                cur.execute("USE `%s`" % dst_db)
                cur.execute(create_sql)
                cur.execute("DROP VIEW `%s`.`%s`" % (src_db, v))
        finally:
            cur.execute("SET FOREIGN_KEY_CHECKS=1")


def _promote_temp_to_clean_db(site, site_config_path, docname, original_db, temp_db, original_conf, root_pw):
    """ترقية ذرّية بمراحل صريحة في .promotion:
    pre -> orig_moving -> orig_moved -> temp_moving -> temp_moved -> config_written
    """
    clean_db = _clean_db_name(site)
    backup_db = _unique_backup_db_name(clean_db, root_pw, conf=original_conf)
    promo_base = {
        "original_db": original_db,
        "clean_db": clean_db,
        "backup_db": backup_db,
        "temp_db": temp_db,
        "docname": docname,
    }

    def set_stage(stage):
        data = dict(promo_base)
        data["stage"] = stage
        _write_promotion(site_config_path, data)

    set_stage("pre")
    conn = _raw_root_conn(root_pw, conf=original_conf)
    moved_orig_to_backup = False
    moved_temp_to_clean = False
    try:
        _kill_temp_connections(root_pw, conf=original_conf, target_db=temp_db)
        _kill_temp_connections(root_pw, conf=original_conf, target_db=original_db)

        set_stage("orig_moving")
        if _db_names_like(original_db, root_pw, conf=original_conf):
            _move_db_objects(conn, original_db, backup_db)
            moved_orig_to_backup = True
            if original_db != clean_db:
                with conn.cursor() as cur:
                    cur.execute(
                        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=%s",
                        (original_db,),
                    )
                    if cur.fetchone()[0] == 0:
                        cur.execute("DROP DATABASE IF EXISTS `%s`" % original_db)
                        _drop_user_all_hosts(cur, original_db)

        # نتأكد إن الاسم النظيف مش مملوك لقاعدة تانية مش تبعنا
        if original_db != clean_db and _db_names_like(clean_db, root_pw, conf=original_conf):
            with conn.cursor() as cur:
                cur.execute(
                    "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=%s",
                    (clean_db,),
                )
                if cur.fetchone()[0] > 0:
                    extra_bak = _unique_backup_db_name(clean_db, root_pw, conf=original_conf)
                    _move_db_objects(conn, clean_db, extra_bak)

        set_stage("orig_moved")
        if os.environ.get("FRAPPE_RESTORE_PAUSE_AFTER_STAGE") == "orig_moved":
            time.sleep(60)

        set_stage("temp_moving")
        _move_db_objects(conn, temp_db, clean_db)
        moved_temp_to_clean = True

        db_user = original_conf.get("db_user") or clean_db
        with conn.cursor() as cur:
            _ensure_db_grants(cur, clean_db, db_user, original_conf.get("db_password") or "", conf=original_conf)
        set_stage("temp_moved")

        final_conf = dict(original_conf)
        final_conf["db_name"] = clean_db
        _write_site_config(site_config_path, final_conf, clean_db)
        set_stage("config_written")

        # ما بنشيلش .pre-restore ولا temp_db غير بعد ما site_config يتكتب بالاسم النضيف بنجاح
        with conn.cursor() as cur:
            cur.execute("DROP DATABASE IF EXISTS `%s`" % temp_db)
            _drop_user_all_hosts(cur, temp_db)
        _clear_promotion(site_config_path)
        _clear_flag(site_config_path)
        try:
            os.remove(site_config_path + ".pre-restore")
        except Exception:
            pass
        return clean_db, backup_db
    except Exception:
        try:
            if moved_orig_to_backup and not moved_temp_to_clean and original_db == clean_db:
                _move_db_objects(conn, backup_db, original_db)
                with conn.cursor() as cur:
                    cur.execute("DROP DATABASE IF EXISTS `%s`" % backup_db)
                _clear_promotion(site_config_path)
        except Exception:
            pass
        raise
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _start_watchdog(docname, site, sites_path, original_conf, temp_db, active_proc_ref, cancel_event, minutes=None):
    """Watchdog حقيقي: يراقب التنفيذ كل 10 ثواني، ولو عدّى 15 دقيقة بيقتل شجرة العملية
    ويرسل إشارة الإلغاء، ومن غير ما يتصل بـ temp_db أبداً."""
    if minutes is None:
        minutes = STUCK_MINUTES
    done_event = threading.Event()

    def watch():
        started = time.time()
        limit = float(minutes) * 60.0
        while not done_event.is_set():
            if done_event.wait(timeout=min(10.0, max(0.5, limit - (time.time() - started)))):
                return
            if time.time() - started >= limit:
                cancel_event.set()
                proc = active_proc_ref[0] if active_proc_ref else None
                _kill_process_tree(proc)
                return

    thread = threading.Thread(target=watch, name="db-restore-watch-%s" % docname, daemon=True)
    thread.start()
    return done_event, thread


def run_restore(docname, started_event=None, timeout_minutes=None):
    doc = frappe.get_doc("Database Restore", docname)
    if doc.status in ("نجح", "فشل", "الملف غير صالح"):
        if started_event is not None:
            started_event.set()
        return
    if not _restore_ui_enabled():
        doc.db_set("status", "فشل", update_modified=False)
        doc.db_set("reason", RESTORE_DISABLED_MSG[:500], update_modified=False)
        doc.db_set("finished_on", now_datetime(), update_modified=False)
        frappe.db.commit()
        if started_event is not None:
            started_event.set()
        return
    if doc.status not in ("قيد الانتظار", "جاري"):
        if started_event is not None:
            started_event.set()
        return

    bench_path = frappe.utils.get_bench_path()
    site = frappe.local.site
    sites_path = frappe.local.sites_path
    site_path = frappe.utils.get_site_path()
    site_config_path = os.path.join(site_path, "site_config.json")
    lock_path = os.path.join(site_path, ".restore.lock")
    bench = _bench(bench_path)

    lock_fp = open(lock_path, "w")
    try:
        try:
            fcntl.flock(lock_fp.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            if started_event is not None:
                started_event.set()
            raise RuntimeError("فيه عملية استرجاع شغالة بالفعل على الموقع %s." % site)

        log = []

        def add(text):
            text = text or ""
            if len(text) > 4000:
                text = text[:2000] + "\n...[مختصر]...\n" + text[-1500:]
            log.append(text)

        def flush():
            """نكتب اللوج على طول عشان الشاشة تشوف التقدم."""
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
                doc.reason = ""
            if status in ("نجح", "فشل", "الملف غير صالح"):
                doc.finished_on = now_datetime()
            _persist(doc)

        # ٠) لو محاولة قديمة سابت الموقع على قاعدة مؤقتة، نرجّعه قبل أي حاجة
        if recover_if_stuck(site=site, sites_path=sites_path):
            _hard_reinit(site, sites_path)
            doc = frappe.get_doc("Database Restore", docname)
            log.append("لقيت الموقع شاور على قاعدة مؤقتة من محاولة اتقطعت — رجّعته للأصلية.")

        doc.db_set("status", "جاري", update_modified=False)
        doc.db_set("reason", "", update_modified=False)
        doc.status = "جاري"
        doc.reason = ""
        doc.started_on = now_datetime()
        doc.db_set("started_on", doc.started_on, update_modified=False)
        frappe.db.commit()
        if started_event is not None:
            started_event.set()

        db_file = _file_path(doc.database_file)
        pub_file = _file_path(doc.public_files) if doc.public_files else None
        priv_file = _file_path(doc.private_files) if doc.private_files else None

        if not db_file:
            log.append("مش لاقي ملف الداتابيز على السيرفر: %s" % doc.database_file)
            save("فشل", reason="مش لاقي ملف الداتابيز على السيرفر.")
            return
        if doc.public_files and not pub_file:
            log.append("مش لاقي ملف المرفقات العامة على السيرفر: %s" % doc.public_files)
            save("فشل", reason="مش لاقي ملف المرفقات العامة على السيرفر.")
            return
        if doc.private_files and not priv_file:
            log.append("مش لاقي ملف المرفقات الخاصة على السيرفر: %s" % doc.private_files)
            save("فشل", reason="مش لاقي ملف المرفقات الخاصة على السيرفر.")
            return

        # ١) فحص الملفات قبل أي لمس للسايت أو لـ site_config.json (حد ٢٥٦ ميجا مفكوكة + تقدم)
        def inspect_tick(mb):
            log.append("… جاري فحص ملف النسخة (%d ميجابايت مفكوكة)" % mb)
            flush()

        reason, expected_tables, expect_companies, capped = _validate_inputs(
            db_file, pub_file, priv_file, on_progress=inspect_tick
        )
        if reason:
            log.append("الملف غير صالح: " + reason)
            log.append("الموقع ما اتلمسش خالص، ومتعملتش ولا نسخة أمان.")
            save("الملف غير صالح", reason=reason)
            return
        if capped:
            log.append("فحص الملفات: سليم (تم فحص أول ٢٥٦ ميجابايت مفكوكة).")
        else:
            log.append("فحص الملفات: سليم (%s جدول)." % expected_tables)

        root_pw, root_src = _detect_root_password(bench_path)
        if root_src and not root_pw:
            root_src = ""
            root_pw = ""
        log.append("باسورد root: %s" % (root_src or "مش موجود"))
        if not root_src:
            log.append(NO_ROOT_PASSWORD_MSG)
            save("فشل", reason=NO_ROOT_PASSWORD_MSG)
            return

        original_conf = _read_site_config(site_config_path)
        original_db = original_conf.get("db_name")
        if not original_db or "_rst_" in original_db:
            log.append("site_config.json مفيهوش db_name سليم (%s) — أوقفت الاسترجاع." % (original_db or ""))
            save("فشل", reason="site_config.json مفيهوش db_name سليم، فمفيش رجوع آمن.")
            return

        temp_db = None
        watchdog_done = None
        try:
            log.append("== نسخة أمان من الوضع الحالي ==")
            flush()
            backup_started = time.time()
            code, out = _run([bench, "--site", site, "backup", "--with-files"], bench_path, check=False)
            add(out)
            if code != 0:
                raise RuntimeError("نسخة الأمان اللي قبل الاسترجاع فشلت (كود %s)." % code)
            safety, safety_problem = _verify_safety_backup(bench_path, site, backup_started)
            if safety_problem:
                raise RuntimeError(
                    "نسخة الأمان مش سليمة (%s) — مش هلمس الداتا ولا الإعدادات." % safety_problem
                )
            log.append("نسخة الأمان: %s (اتفحصت: gzip سليم + جداول المستخدمين موجودة)" % safety)

            killed = _kill_temp_connections(root_pw, conf=original_conf)
            if killed:
                log.append("قفلت %s اتصال قديم على قواعد مؤقتة." % killed)

            temp_db = _temp_db_name(site)
            log.append("القاعدة المؤقتة: %s (القاعدة الأصلية %s مش هتتلمس)" % (temp_db, original_db))

            # عند لحظة بدء التنفيذ الفعلي فقط: نكتب علامة .pre-restore و .restoring ثم نبدّل site_config ذرّيًا
            _write_marker(site_config_path)
            _set_flag(
                site_config_path,
                extra={
                    "docname": doc.name,
                    "temp_db": temp_db,
                    "site": site,
                    "bench_path": bench_path,
                },
            )
            # وضع الصيانة أثناء نافذة الاسترجاع: الموقع شاور على القاعدة المؤقتة، فأي حد
            # يفتحه لازم يشوف صفحة صيانة واضحة بدل أخطاء حمراء، ومفيش كتابة من مستخدم
            # تدخل القاعدة المؤقتة وهي بتتبني. بيرجع لأصله مع كتابة الإعدادات النهائية.
            window_conf = dict(original_conf)
            window_conf["maintenance_mode"] = 1
            _write_site_config(site_config_path, window_conf, temp_db)
            frappe.conf.db_name = temp_db
            log.append(
                "الموقع في وضع الصيانة (maintenance_mode) لحد ما الاسترجاع يخلص — "
                "أي حد يفتح الموقع هيشوف صفحة صيانة، مش أخطاء."
            )

            log.append("\n== الاسترجاع ==")
            flush()
            args = ["--site", site, "restore", db_file, "--force"]
            if pub_file:
                args += ["--with-public-files", pub_file]
            if priv_file:
                args += ["--with-private-files", priv_file]
            log.append("$ " + " ".join([bench] + args))

            active_proc_ref = [None]
            cancel_event = threading.Event()
            minutes = STUCK_MINUTES if timeout_minutes is None else timeout_minutes
            watchdog_done, _wthread = _start_watchdog(
                doc.name,
                site,
                sites_path,
                original_conf,
                temp_db,
                active_proc_ref,
                cancel_event,
                minutes=minutes,
            )

            def on_spawn(proc):
                active_proc_ref[0] = proc
                _set_flag(
                    site_config_path,
                    extra={
                        "docname": doc.name,
                        "temp_db": temp_db,
                        "sub_pid": proc.pid,
                        "site": site,
                        "bench_path": bench_path,
                    },
                )

            def tick(secs, out):
                last_line = ""
                for line in reversed((out or "").strip().splitlines()):
                    if line.strip():
                        last_line = line.strip()[:120]
                        break
                log.append("… الاستيراد شغال (%d ثانية) %s" % (secs, last_line))
                flush()

            code, out = _restore(
                bench,
                bench_path,
                args,
                root_pw,
                timeout=max(60, int(float(minutes) * 60)),
                on_tick=tick,
                on_spawn=on_spawn,
                on_exit=lambda: active_proc_ref.__setitem__(0, None),
                cancel_event=cancel_event,
            )
            add(out)
            flush()
            if watchdog_done is not None:
                watchdog_done.set()

            if code != 0:
                if cancel_event.is_set():
                    raise RuntimeError(
                        "الاسترجاع عدّى %s دقيقة من غير نتيجة — اتقفل ورجّعت إعدادات السايت" % minutes
                    )
                raise RuntimeError("الاسترجاع رجع كود %s" % code)

            log.append("\n== تحقق من القاعدة المسترجعة ==")
            verified, detail = _verify_restored_db(
                temp_db,
                root_pw,
                expected_tables=expected_tables,
                expect_companies=expect_companies,
                conf=original_conf,
            )
            add(detail)
            if not verified:
                raise RuntimeError("التحقق فشل — القاعدة المسترجعة ناقصة، مش بنبدّل.")

            # تبديل القاعدة لاسم نظيف وحفظ القديمة باسم مؤقت بتاريخ، ثم حذف القاعدة المؤقتة
            clean_db, backup_db = _promote_temp_to_clean_db(
                site, site_config_path, doc.name, original_db, temp_db, original_conf, root_pw
            )
            temp_db = None  # القاعدة المؤقتة اتنقلت واتحذفت

            _hard_reinit(site, sites_path)
            log.append("\n== التبديل ==")
            log.append(
                "db_name بقى %s. القاعدة السابقة اتنقلت إلى %s، والقاعدة المؤقتة اتحذفت."
                % (clean_db, backup_db)
            )

            log.append("\n== الخطوات بعد الاسترجاع ==")
            failed = []
            eo_installed = os.path.isdir(os.path.join(bench_path, "apps", "eo_bridge"))

            def step(label, step_args):
                s_code, s_out = _run([bench, "--site", site] + step_args, bench_path, check=False)
                good = s_code == 0
                log.append(("[\u2714] " if good else "[\u2716] ") + label)
                if not good:
                    add(s_out[-1200:])
                    failed.append(label)
                flush()
                return good

            step("migrate (بناء الجداول الناقصة زي tabDatabase Restore)", ["migrate"])
            if eo_installed:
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
                if expect_companies and checks.get("tabCompany", -1) <= 0:
                    failed.append("جدول الشركات فاضي أو ناقص")
                if checks.get("tabDatabase Restore", -1) < 0:
                    failed.append("جدول Database Restore لسه مش موجود (محتاج migrate)")
                if eo_installed and (checks.get("Integrations.parent_page") or "") != "":
                    failed.append(
                        "السايدبار: Integrations.parent_page = %r" % checks.get("Integrations.parent_page")
                    )
                if (checks.get("language") or "") != "ar":
                    failed.append("لغة النظام مش ar")
            except Exception:
                add(frappe.get_traceback())
                failed.append("التحقق بعد الاسترجاع فشل")

            log.append(
                "\nملاحظة: باسورد Administrator وباقي المستخدمين بقوا بتوع النسخة اللي استرجعت. "
                "لو مش قادر تدخل: bench --site %s set-admin-password --logout-all-sessions" % site
            )
            if failed:
                log.append("\nالاسترجاع تم، بس الخطوات دي محتاجة تدخل: " + "، ".join(failed))
                save("نجح مع ملاحظات", reason=POST_STEPS_PARTIAL % "، ".join(failed))
            else:
                log.append("\nخلص بنجاح — كل الخطوات عدّت.")
                save("نجح")
            # الحالة اتكتبت الأول، وبعدها إعادة التشغيل — عشان لو الخدمة قامت والـthread مات،
            # النتيجة تفضل مسجلة في المستند.
            if _restart_after_restore(bench, bench_path, log, flush):
                try:
                    save(None)
                except Exception:
                    pass
        except Exception as exc:
            if watchdog_done is not None:
                watchdog_done.set()
            err_msg = str(exc) or "فشل غير متوقع"
            add("\nخطأ:\n" + frappe.get_traceback())
            log.append("\n== رجوع لإعدادات السايت الأصلية ==")
            try:
                restored_conf = _restore_from_marker(site_config_path)
                if not restored_conf:
                    _write_site_config(site_config_path, original_conf, original_db)
                frappe.conf.db_name = original_db
                _hard_reinit(site, sites_path)
                _run([bench, "--site", site, "clear-cache"], bench_path, check=False)
                log.append("site_config رجع زي ما كان: db_name = %s" % original_db)
                try:
                    os.remove(site_config_path + ".pre-restore")
                except Exception:
                    pass
            except Exception:
                add("مقدرتش أرجّع site_config:\n" + frappe.get_traceback())
            _clear_promotion(site_config_path)
            _clear_flag(site_config_path)
            reason_tail = ""
            if temp_db:
                _kill_temp_connections(root_pw, conf=original_conf)
                dropped, msg = _drop_temp_db(temp_db, root_pw, bench_path, conf=original_conf)
                log.append(msg)
                if dropped:
                    reason_tail = " والقاعدة المؤقتة اتشالت."
                else:
                    reason_tail = " بس القاعدة المؤقتة (%s) لسه موجودة — محتاجة تتحذف يدوي." % temp_db
            try:
                save(
                    "فشل",
                    reason="%s — السايت رجع لقاعدته الأصلية (%s).%s"
                    % (err_msg[:220], original_db, reason_tail),
                )
            except Exception:
                pass
    finally:
        try:
            fcntl.flock(lock_fp.fileno(), fcntl.LOCK_UN)
        except Exception:
            pass
        try:
            lock_fp.close()
        except Exception:
            pass
