"""اختبار أمان الاسترجاع — بيتشغل في CI بعد ما السايت يتركب.

بيختبر كل الحالات الحرجة:
  ٠) استرجاع اتقطع (محاكاة + قتل حقيقي بـ SIGKILL في نص التنفيذ)
  أ) استرجاع ناجح + التحقق من الاسم النظيف + نسخة _bak_ + مفيش _rst_
  ب) استرجاع فاشل في آخر SQL (السايت يرجع سليم ومفيش _rst_)
  ب-٢) نسخ مرفوضة (غير gzip / ناقصة): site_config يفضل مطابق بايت ببايت
  ب-٣) فشل بدء الـ thread: فشل فوري برسالة واضحة والسايت يفضل شغال
  ب-٤) مهلة الـ watchdog: يقتل العملية المعلقة ويرجّع الإعدادات
  ج) استرجاع نسخة قديمة حقيقية (الديمو)

بيخرج بكود 1 لو أي تأكيد فشل.
"""

import glob
import gzip
import json
import os
import signal
import subprocess
import sys
import threading
import time
import uuid

BENCH = os.path.expanduser("~/frappe/frappe-bench")
SITE = "site1.local"
SITE_DIR = os.path.join(BENCH, "sites", SITE)
CONF_PATH = os.path.join(SITE_DIR, "site_config.json")
REPORT_PATH = "/tmp/dr_report.md"

os.chdir(BENCH)
for _d in (
    os.path.join(BENCH, "logs"),
    os.path.join(os.path.dirname(BENCH), "logs"),
    os.path.join(BENCH, "sites", SITE, "logs"),
    os.path.join(BENCH, SITE, "logs"),
    os.path.join(os.path.dirname(BENCH), SITE, "logs"),
):
    os.makedirs(_d, exist_ok=True)
sys.path.insert(0, os.path.join(BENCH, "sites"))
sys.path.insert(0, os.path.join(BENCH, "apps"))

import frappe  # noqa: E402

failures = []


def check(cond, label, extra=""):
    print(("PASS  " if cond else "FAIL  ") + label + ((" | " + str(extra)) if extra else ""))
    if not cond:
        failures.append(label)


def root_pw():
    """باسورد root: من common_site_config لو موجود، وإلا من البيئة، وإلا root."""
    for path in (
        os.path.join(BENCH, "sites", "common_site_config.json"),
        os.path.join(BENCH, "common_site_config.json"),
    ):
        try:
            with open(path) as f:
                pw = (json.load(f) or {}).get("root_password")
            if pw:
                return pw
        except (OSError, ValueError):
            pass
    return os.environ.get("MARIADB_ROOT_PASSWORD") or "root"


def mysql_root(sql):
    """بيجرّب الباسوردات المحتملة بالترتيب — الـCI بيعمل root/root."""
    attempts = []
    for pw in (root_pw(), "root", ""):
        args = ["mysql", "-uroot", "-N", "-B", "-e", sql]
        if pw:
            args.insert(2, "--password=%s" % pw)
        if args not in attempts:
            attempts.append(args)
    err = ""
    for args in attempts:
        proc = subprocess.run(args, capture_output=True, text=True)
        if proc.returncode == 0:
            return [line for line in proc.stdout.splitlines() if line.strip()]
        err = proc.stderr.strip() or err
    raise RuntimeError(err or "mysql failed")


def read_conf():
    with open(CONF_PATH) as f:
        return json.load(f)


def read_conf_bytes():
    with open(CONF_PATH, "rb") as f:
        return f.read()


def all_dbs():
    return mysql_root("SHOW DATABASES;")


def rst_dbs():
    return [d for d in all_dbs() if "_rst_" in d]


def bak_dbs(prefix="site1_local_bak_"):
    return sorted(d for d in all_dbs() if d.startswith(prefix))


def db_exists(name):
    rows = mysql_root(
        "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='%s';" % name
    )
    return bool(rows and rows[0] == "1")


def table_count(db):
    rows = mysql_root(
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='%s';" % db
    )
    return int(rows[0]) if rows else 0


def reinit():
    """نقرا site_config من جديد."""
    try:
        frappe.destroy()
    except Exception:
        pass
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))
    frappe.connect()
    frappe.set_user("Administrator")


def run_one(backup_path, timeout=600):
    """بيعمل مستند استرجاع وبيشغّله من enqueue_restore، وبيستنى النتيجة بمهلة."""
    from restore_app.restore_app.doctype.database_restore.database_restore import enqueue_restore

    reinit()
    doc = frappe.get_doc({"doctype": "Database Restore", "database_file": os.path.basename(backup_path)})
    doc.insert(ignore_permissions=True, set_name="DR-T%s" % uuid.uuid4().hex[:8].upper())
    frappe.db.commit()

    started = time.time()
    print("::notice::DR %s: بدأ الاسترجاع (%s)" % (doc.name, os.path.basename(backup_path)))
    enqueue_restore(doc.name)
    try:
        first = frappe.db.get_value("Database Restore", doc.name, "status") or "جاري"
    except Exception:
        first = "جاري"
    print("  بعد enqueue: status=%s (%.1fs)" % (first, time.time() - started))

    final = ("نجح", "فشل", "نجح مع ملاحظات", "الملف غير صالح")
    check(first in final or first == "جاري", "الحالة «جاري» بعد الطلب مباشرة", first)
    status = first
    poll_count = 0
    while time.time() - started < timeout:
        try:
            frappe.db.rollback()
            status = frappe.db.get_value("Database Restore", doc.name, "status") or "جاري"
        except Exception:
            status = "جاري"
            try:
                reinit()
            except Exception:
                pass
        poll_count += 1
        if poll_count % 6 == 0:
            print("::notice::DR %s: %s بعد %.0f ثانية" % (doc.name, status, time.time() - started))
        if status in final:
            break
        time.sleep(5)
    elapsed = time.time() - started

    try:
        reason = frappe.db.get_value("Database Restore", doc.name, "reason")
    except Exception:
        reason = ""
    print("  DR=%s status=%s بعد %.0f ثانية reason=%s" % (doc.name, status, elapsed, (reason or "")[:300]))
    try:
        log = frappe.db.get_value("Database Restore", doc.name, "log") or ""
    except Exception:
        log = ""
    tail = log[-6000:]
    keys = ("error", "traceback", "خطأ", "فشل", "returned", "denied", "exception", "مقدرت", "علّق")
    picked = [ln for ln in tail.splitlines() if any(k in ln.lower() for k in keys)]
    print("  --- أهم سطور اللوج ---")
    for line in picked[-40:]:
        print("    " + line)
    print("  --- /أهم سطور اللوج ---")
    report = "### %s — %s (%.0f ثانية)\n\n```\n%s\n```\n\n" % (doc.name, status, elapsed, tail)
    for target in (os.environ.get("GITHUB_STEP_SUMMARY"), REPORT_PATH):
        if not target:
            continue
        try:
            with open(target, "a", encoding="utf-8") as f:
                f.write(report)
        except Exception:
            pass
    return status, elapsed, doc.name, reason, log


def main():
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))
    frappe.connect()

    conf_before = read_conf()
    original_db = conf_before.get("db_name")
    print("original db_name =", original_db)
    check(bool(original_db), "site_config فيه db_name")
    check(db_exists(original_db), "القاعدة الأصلية موجودة قبل الاختبار", original_db)

    users_before = mysql_root("SELECT COUNT(*) FROM `%s`.`tabUser`;" % original_db)[0]
    items_before = mysql_root("SELECT COUNT(*) FROM `%s`.`tabItem`;" % original_db)[0]
    print("tabUser before =", users_before, "tabItem before =", items_before)

    backups = sorted(
        glob.glob(os.path.join(SITE_DIR, "private", "backups", "*-database.sql.gz")),
        key=os.path.getmtime,
    )
    check(bool(backups), "فيه نسخة احتياطية على القرص")
    if not backups:
        return
    backup = backups[-1]
    print("backup =", os.path.basename(backup), os.path.getsize(backup), "bytes")

    # ---------- ٠) محاكاة استرجاع اتقطع في النص ----------
    print("\n== ٠) استرجاع اتقطع في النص (علامة + اتصال سايب) ==")
    from restore_app.restore_app.doctype.database_restore.database_restore import (
        _kill_temp_connections,
        recover_if_stuck,
    )

    good_conf = read_conf()
    good_raw = read_conf_bytes()
    good_db = good_conf.get("db_name")
    zombie_db = "site1_local_rst_zombie"
    rpw = root_pw()

    import pymysql

    root_conn = pymysql.connect(host="127.0.0.1", user="root", password=rpw, autocommit=True)
    with root_conn.cursor() as cur:
        cur.execute("CREATE DATABASE IF NOT EXISTS `%s`" % zombie_db)
    zombie = pymysql.connect(host="127.0.0.1", user="root", password=rpw, database=zombie_db)
    with zombie.cursor() as cur:
        cur.execute("select 1")

    with open(CONF_PATH + ".pre-restore", "wb") as f:
        f.write(good_raw)
    bad_conf = dict(good_conf)
    bad_conf["db_name"] = zombie_db
    bad_conf["db_password"] = "wrong_temp_pw"
    with open(CONF_PATH, "w") as f:
        json.dump(bad_conf, f)

    try:
        frappe.destroy()
    except Exception:
        pass
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))

    recovered = recover_if_stuck()
    check(recovered, "الاسترجاع اللي اتقطع اترجّع لوحده", recovered)
    check(read_conf_bytes() == good_raw, "site_config رجع مطابق بايت ببايت بعد الاسترداد")
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "علامة .pre-restore اتشالت")
    check(not os.path.exists(CONF_PATH + ".restoring"), "علامة .restoring اتشالت")
    try:
        zombie.ping()
        still_open = True
    except Exception:
        still_open = False
    check(not still_open, "الاتصالات السايبة على القاعدة المؤقتة اتقفلت")
    check(not rst_dbs(), "القاعدة المؤقتة zombie اتشالت", rst_dbs())
    try:
        root_conn.close()
    except Exception:
        pass
    reinit()

    # ---------- أ) استرجاع ناجح ----------
    print("\n== أ) استرجاع ناجح ==")
    status, elapsed, _docname, _reason, log_text = run_one(backup)
    check(elapsed < 900, "الاسترجاع خلص في وقت معقول (أقل من ١٥ دقيقة)", "%.0f ثانية" % elapsed)
    conf_after = read_conf()
    new_db = conf_after.get("db_name")
    check(status in ("نجح", "نجح مع ملاحظات"), "الحالة نجح", status)
    check(new_db == "site1_local", "db_name اتحول للاسم النظيف site1_local", new_db)
    check(bool(new_db) and "_rst_" not in new_db, "db_name مفيهوش _rst_", new_db)
    if new_db:
        check(db_exists(new_db), "القاعدة النظيفة موجودة", new_db)
        check(table_count(new_db) > 50, "القاعدة الجديدة فيها جداول", table_count(new_db))
        users_after = mysql_root("SELECT COUNT(*) FROM `%s`.`tabUser`;" % new_db)[0]
        check(users_after == users_before, "عدد المستخدمين زي ما هو", "%s == %s" % (users_after, users_before))
    baks = bak_dbs()
    check(bool(baks), "القاعدة السابقة اتحفظت باسم _bak_ مؤرخ", baks)
    check(not rst_dbs(), "مفيش أي قاعدة _rst_ فاضلة بعد النجاح", rst_dbs())
    check(conf_after.get("db_password") == conf_before.get("db_password"), "db_password ماتغيّرش")
    check(conf_after.get("encryption_key") == conf_before.get("encryption_key"), "encryption_key ماتغيّرش")
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "ملف .pre-restore اتشال بعد النجاح")
    check(not os.path.exists(CONF_PATH + ".restoring"), "ملف .restoring اتشال بعد النجاح")
    check("الاستيراد شغال" in (log_text or "") or "الاسترجاع" in (log_text or ""), "سجل التقدم اتكتب")

    # ---------- أ-٢) قتل عملية استرجاع شغالة في النص بـ SIGKILL ----------
    print("\n== أ-٢) استرجاع اتقتل في النص (SIGKILL) ==")
    reinit()
    sig_doc = frappe.get_doc({"doctype": "Database Restore", "database_file": os.path.basename(backup)})
    sig_doc.insert(ignore_permissions=True, set_name="DR-SIG%s" % uuid.uuid4().hex[:6].upper())
    frappe.db.commit()
    conf_before_sig = read_conf()
    db_before_sig = conf_before_sig.get("db_name")
    raw_before_sig = read_conf_bytes()

    child_code = """
import os, sys
BENCH = os.path.expanduser("~/frappe/frappe-bench")
os.chdir(BENCH)
sys.path.insert(0, os.path.join(BENCH, "sites"))
sys.path.insert(0, os.path.join(BENCH, "apps"))
import frappe
from restore_app.restore_app.doctype.database_restore.database_restore import run_restore
frappe.init(site="site1.local", sites_path=os.path.join(BENCH, "sites"))
frappe.connect()
frappe.set_user("Administrator")
run_restore(sys.argv[1])
"""
    proc = subprocess.Popen(
        [os.path.join(BENCH, "env", "bin", "python"), "-c", child_code, sig_doc.name],
        cwd=BENCH,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    flag_seen = False
    sub_pid = None
    active_temp_db = None
    wait_start = time.time()
    while time.time() - wait_start < 180:
        if proc.poll() is not None:
            break
        if os.path.exists(CONF_PATH + ".restoring") and "_rst_" in (read_conf().get("db_name") or ""):
            try:
                fdata = json.load(open(CONF_PATH + ".restoring"))
                sub_pid = fdata.get("sub_pid")
                active_temp_db = fdata.get("temp_db")
                if sub_pid and active_temp_db:
                    flag_seen = True
                    break
            except Exception:
                pass
        time.sleep(0.5)

    check(flag_seen, "الاسترجاع دخل مرحلة bench restore فعليًا قبل القتل", (sub_pid, active_temp_db))
    if flag_seen and active_temp_db:
        db_wait = time.time()
        while time.time() - db_wait < 8 and proc.poll() is None:
            if db_exists(active_temp_db):
                break
            time.sleep(0.2)
    zombie_sig = None
    if active_temp_db and db_exists(active_temp_db):
        try:
            zombie_sig = pymysql.connect(host="127.0.0.1", user="root", password=rpw, database=active_temp_db)
            with zombie_sig.cursor() as cur:
                cur.execute("select 1")
        except Exception:
            zombie_sig = None

    os.kill(proc.pid, signal.SIGKILL)
    proc.wait(timeout=10)
    check(os.path.exists(CONF_PATH + ".pre-restore"), "علامة .pre-restore موجودة لحظة القتل")
    check("_rst_" in (read_conf().get("db_name") or ""), "site_config كان مشاور على _rst_ لحظة القتل")

    try:
        frappe.destroy()
    except Exception:
        pass
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))
    did_recover = recover_if_stuck()
    check(did_recover, "recover_if_stuck رجّعت السايت بعد SIGKILL")
    check(read_conf().get("db_name") == db_before_sig, "db_name رجع للأصلي بعد SIGKILL", read_conf().get("db_name"))
    check(read_conf_bytes() == raw_before_sig, "site_config رجع مطابق بايت ببايت بعد SIGKILL")
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "علامة .pre-restore اتشالت بعد SIGKILL")
    check(not os.path.exists(CONF_PATH + ".restoring"), "علامة .restoring اتشالت بعد SIGKILL")
    check(not os.path.exists(CONF_PATH + ".promotion"), "علامة .promotion اتشالت بعد SIGKILL")
    if sub_pid:
        sub_alive = True
        try:
            os.kill(int(sub_pid), 0)
        except OSError:
            sub_alive = False
        check(not sub_alive, "عملية bench restore الابن اتقتلت بعد SIGKILL", sub_pid)
    if zombie_sig is not None:
        try:
            zombie_sig.ping()
            z_alive = True
        except Exception:
            z_alive = False
        check(not z_alive, "الاتصال السايب على القاعدة المؤقتة اتقفل بعد SIGKILL")
    check(not rst_dbs(), "مفيش أي قاعدة _rst_ فاضلة بعد SIGKILL", rst_dbs())
    reinit()
    sig_status = frappe.db.get_value("Database Restore", sig_doc.name, "status")
    check(sig_status == "فشل", "سجل الطلب المقتول اتحول لحالة فشل", sig_status)
    items_after_sig = str(frappe.db.count("Item"))
    check(items_after_sig == items_before, "السايت شغال وبياناته سليمة بعد SIGKILL", items_after_sig)

    # ---------- أ-٣) kill -9 بالظبط بين orig_moved و temp_moving ----------
    print("\n== أ-٣) SIGKILL بالظبط بين orig_moved و temp_moving ==")
    reinit()
    promo_doc = frappe.get_doc({"doctype": "Database Restore", "database_file": os.path.basename(backup)})
    promo_doc.insert(ignore_permissions=True, set_name="DR-PRM%s" % uuid.uuid4().hex[:6].upper())
    frappe.db.commit()

    promo_env = dict(os.environ)
    promo_env["FRAPPE_RESTORE_PAUSE_AFTER_STAGE"] = "orig_moved"
    promo_proc = subprocess.Popen(
        [os.path.join(BENCH, "env", "bin", "python"), "-c", child_code, promo_doc.name],
        cwd=BENCH,
        env=promo_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    promo_seen = None
    p_wait = time.time()
    while time.time() - p_wait < 240:
        if promo_proc.poll() is not None:
            break
        if os.path.exists(CONF_PATH + ".promotion"):
            try:
                pdata = json.load(open(CONF_PATH + ".promotion"))
                if pdata.get("stage") == "orig_moved":
                    promo_seen = pdata
                    break
            except Exception:
                pass
        time.sleep(0.2)

    check(bool(promo_seen), "الاسترجاع وصل لمرحلة orig_moved قبل القتل", promo_seen)
    if promo_seen:
        check(table_count(promo_seen["original_db"]) == 0, "الأصلي فاضي لحظة orig_moved", promo_seen["original_db"])
        check(table_count(promo_seen["backup_db"]) > 50, "_bak_ فيها الجداول لحظة orig_moved", promo_seen["backup_db"])

    os.kill(promo_proc.pid, signal.SIGKILL)
    promo_proc.wait(timeout=10)

    try:
        frappe.destroy()
    except Exception:
        pass
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))
    promo_recovered = recover_if_stuck()
    check(promo_recovered, "recover_if_stuck رجّعت السايت بعد SIGKILL عند orig_moved")
    conf_after_promo = read_conf()
    after_promo_db = conf_after_promo.get("db_name")
    expected_bak = promo_seen["backup_db"] if promo_seen else ""
    check(after_promo_db == expected_bak, "الموقع اتوجّه على قاعدة _bak_ السليمة", after_promo_db)
    check(bool(after_promo_db) and table_count(after_promo_db) > 50, "قاعدة الموقع بعد الاسترداد فيها بيانات", table_count(after_promo_db) if after_promo_db else 0)
    check(not rst_dbs(), "مفيش أي قاعدة _rst_ فاضلة بعد القتل عند orig_moved", rst_dbs())
    check(not os.path.exists(CONF_PATH + ".promotion"), "علامة .promotion اتشالت")
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "علامة .pre-restore اتشالت")
    check(not os.path.exists(CONF_PATH + ".restoring"), "علامة .restoring اتشالت")
    reinit()
    promo_items = str(frappe.db.count("Item"))
    check(promo_items == items_before, "الموقع رجع على قاعدة فيها نفس البيانات بعد orig_moved SIGKILL", promo_items)
    promo_doc_status = frappe.db.get_value("Database Restore", promo_doc.name, "status")
    check(promo_doc_status == "فشل", "سجل الطلب المقتول عند orig_moved بقى فشل", promo_doc_status)

    # ---------- ب) استرجاع فاشل في آخر SQL ----------
    print("\n== ب) استرجاع فاشل متعمد ==")
    bad = os.path.join(SITE_DIR, "private", "backups", "zz-bad-backup-database.sql.gz")
    with gzip.open(backup, "rb") as src, gzip.open(bad, "wb") as dst:
        while True:
            chunk = src.read(1 << 20)
            if not chunk:
                break
            dst.write(chunk)
        dst.write(b"\nINSERT INTO nosuchtable VALUES (1);\n")

    db_before_bad = read_conf().get("db_name")
    raw_before_bad = read_conf_bytes()
    status, _, _, _, _ = run_one(bad)
    check(status in ("فشل", "الملف غير صالح"), "الحالة فشل", status)
    check(read_conf().get("db_name") == db_before_bad, "db_name رجع زي ما كان", read_conf().get("db_name"))
    check(read_conf_bytes() == raw_before_bad, "site_config رجع مطابق بايت ببايت بعد الفشل")
    check(db_exists(db_before_bad), "قاعدة السايت لسه موجودة بعد الفشل", db_before_bad)
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "ملف .pre-restore اتشال بعد الفشل")
    check(not os.path.exists(CONF_PATH + ".restoring"), "ملف .restoring اتشال بعد الفشل")
    check(not rst_dbs(), "مفيش قاعدة _rst_ اتسابت بعد الفشل", rst_dbs())
    try:
        os.remove(bad)
    except OSError:
        pass

    # ---------- ب-٢) نسخ مرفوضة: site_config يفضل مطابق بايت ببايت ----------
    print("\n== ب-٢) نسخ مرفوضة (site_config يفضل مطابق بايت ببايت) ==")
    not_gzip = os.path.join(SITE_DIR, "private", "backups", "zz-not-gzip-database.sql.gz")
    with open(not_gzip, "wb") as f:
        f.write(b"NOT_A_GZIP_FILE_CONTENT_1234567890")
    raw_before_ngz = read_conf_bytes()
    dbs_before_ngz = set(all_dbs())
    status, _, _, _, _ = run_one(not_gzip)
    check(status == "الملف غير صالح", "الملف غير الـgzip اترفض", status)
    check(read_conf_bytes() == raw_before_ngz, "site_config مطابق بايت ببايت بعد رفض غير gzip")
    check(set(all_dbs()) == dbs_before_ngz, "مفيش قاعدة اتعملت أو اتلمست بعد رفض غير gzip")
    try:
        os.remove(not_gzip)
    except OSError:
        pass

    incomplete = os.path.join(SITE_DIR, "private", "backups", "zz-incomplete-database.sql.gz")
    with gzip.open(incomplete, "wb") as f:
        f.write(b"CREATE TABLE tabSingles (x int);\n")
    raw_before_inc = read_conf_bytes()
    dbs_before_inc = set(all_dbs())
    status, _, _, _, _ = run_one(incomplete)
    check(status in ("فشل", "الملف غير صالح"), "النسخة الناقصة اترفضت", status)
    check(read_conf_bytes() == raw_before_inc, "site_config مطابق بايت ببايت مع النسخة الناقصة")
    check(set(all_dbs()) == dbs_before_inc, "مفيش قاعدة اتلمست مع النسخة الناقصة")
    try:
        os.remove(incomplete)
    except OSError:
        pass

    # ---------- ب-٣) تعذّر بدء الـthread ----------
    print("\n== ب-٣) الـthread مش قادر يبدأ ==")
    from restore_app.restore_app.doctype.database_restore import database_restore as dr

    reinit()
    th_doc = frappe.get_doc({"doctype": "Database Restore", "database_file": os.path.basename(backup)})
    th_doc.insert(ignore_permissions=True, set_name="DR-TH%s" % uuid.uuid4().hex[:7].upper())
    frappe.db.commit()
    raw_before_th = read_conf_bytes()

    orig_thread_start = dr._start_restore_thread

    def fail_thread(*a, **kw):
        raise RuntimeError("cannot start thread: OS limit")

    dr._start_restore_thread = fail_thread
    threw = False
    t0 = time.time()
    try:
        dr.enqueue_restore(th_doc.name)
    except Exception as exc:
        threw = True
        print("  enqueue_restore رمى خطأ فوري في %.2fs: %s" % (time.time() - t0, str(exc)[:150]))
    finally:
        dr._start_restore_thread = orig_thread_start

    frappe.db.rollback()
    th_row = frappe.db.get_value("Database Restore", th_doc.name, ["status", "reason"], as_dict=True)
    check(threw, "enqueue_restore رفض الطلب فورًا لما الـthread فشل يبدأ")
    check((time.time() - t0) < 5.0, "الفشل حصل في ثواني مش معلق", "%.2fs" % (time.time() - t0))
    check(th_row and th_row.status == "فشل", "الحالة اتقلبت «فشل» فورًا", th_row and th_row.status)
    check("تعذر بدء الاسترجاع" in ((th_row and th_row.reason) or ""), "سبب الفشل واضح", th_row and th_row.reason)
    check(read_conf_bytes() == raw_before_th, "site_config ماتلمسش لما الـthread فشل يبدأ")
    check(str(frappe.db.count("Item")) == items_before, "السايت شغال طبيعي بعد فشل بدء الـthread")

    # ---------- ب-٤) اختبار الـ watchdog لما subprocess يعلّق ----------
    print("\n== ب-٤) اختبار الـ watchdog ==")
    active_proc_ref = [None]
    cancel_ev = threading.Event()
    wd_done, _ = dr._start_watchdog(
        "DR-WDTEST", SITE, os.path.join(BENCH, "sites"), conf_before, None, active_proc_ref, cancel_ev, minutes=0.05
    )
    wd_err = False
    t_wd = time.time()
    try:
        dr._run_streaming(
            ["python3", "-c", "import time; time.sleep(60)"],
            BENCH,
            timeout=60,
            on_spawn=lambda p: active_proc_ref.__setitem__(0, p),
            cancel_event=cancel_ev,
        )
    except RuntimeError as exc:
        wd_err = "watchdog" in str(exc)
    finally:
        wd_done.set()
    check(wd_err and (time.time() - t_wd) < 15, "الـwatchdog قتل العملية المعلقة وأوقفها", "%.1fs" % (time.time() - t_wd))

    # ---------- ج) نسخة قديمة حقيقية ----------
    print("\n== ج) استرجاع نسخة قديمة حقيقية ==")
    old_files = sorted(
        glob.glob(os.path.join(SITE_DIR, "private", "backups", "old-*database.sql.gz"))
        + glob.glob(os.path.join(SITE_DIR, "private", "backups", "2026*database.sql.gz")),
        key=os.path.getmtime,
    )
    if not old_files:
        print("SKIP  مفيش نسخة قديمة محمّلة")
    else:
        old_backup = old_files[0]
        print("old backup =", os.path.basename(old_backup), os.path.getsize(old_backup), "bytes")
        status, elapsed_old, _, _, _ = run_one(old_backup)
        check(elapsed_old < 900, "استرجاع النسخة القديمة خلص في وقت معقول", "%.0f ثانية" % elapsed_old)
        check(status in ("نجح", "نجح مع ملاحظات"), "حالة استرجاع النسخة القديمة", status)

        try:
            reinit()
            info = dr.verify_after_restore()
            print("  verify:", info)
            check(info.get("tabDatabase Restore", -1) >= 0, "tabDatabase Restore اتبنى بعد migrate", info.get("tabDatabase Restore"))
            check(info.get("tabUser", -1) > 0, "جدول المستخدمين فيه بيانات", info.get("tabUser"))
            check((info.get("language") or "") == "ar", "لغة النظام ar", info.get("language"))
            new_db = read_conf().get("db_name")
            check(new_db == "site1_local", "النسخة القديمة استقرت على الاسم النظيف site1_local", new_db)
            check(not rst_dbs(), "مفيش أي قاعدة _rst_ بعد النسخة القديمة", rst_dbs())
            check(len(bak_dbs()) >= 2, "النسخ السابقة محفوظة بأسماء _bak_", bak_dbs())
        except Exception:
            import traceback

            traceback.print_exc()
            check(False, "فحص ما بعد استرجاع النسخة القديمة")

    print("\n== النتيجة ==")
    if failures:
        print("FAILED: %d تأكيد فشل:" % len(failures))
        for f in failures:
            print("  -", f)
        sys.exit(1)
    print("ALL_RESTORE_SAFETY_CHECKS_PASSED")


def publish_report():
    try:
        if failures and os.path.exists(REPORT_PATH) and os.environ.get("GH_TOKEN"):
            subprocess.run(
                [
                    "gh",
                    "issue",
                    "create",
                    "--repo",
                    os.environ.get("GITHUB_REPOSITORY", "saifelsheikh300/erpnext-15"),
                    "--title",
                    "restore-safety log %s" % os.environ.get("GITHUB_RUN_ID", ""),
                    "--body-file",
                    REPORT_PATH,
                ],
                check=False,
            )
    except Exception:
        pass


if __name__ == "__main__":
    try:
        main()
    except Exception:
        import traceback

        traceback.print_exc()
        try:
            with open(REPORT_PATH, "a", encoding="utf-8") as f:
                f.write("\n### انهيار السكربت\n\n```\n%s\n```\n" % traceback.format_exc()[-4000:])
        except Exception:
            pass
        failures.append("uncaught_exception")
        publish_report()
        sys.exit(1)
    publish_report()
