"""اختبار أمان الاسترجاع — بيتشغل في CI بعد ما السايت يتركب.

بيتأكد من حاجتين:
  أ) استرجاع ناجح: القاعدة الجديدة فيها البيانات، وdb_name اتحوّل بعد التحقق.
  ب) استرجاع فاشل متعمد: db_name رجع زي ما كان، القاعدة الأصلية لسه موجودة،
     والقاعدة المؤقتة اتشالت.

بيخرج بكود 1 لو أي تأكيد فشل.
"""

import glob
import gzip
import json
import os
import subprocess
import sys
import time
import uuid

BENCH = os.path.expanduser("~/frappe/frappe-bench")
SITE = "site1.local"
SITE_DIR = os.path.join(BENCH, "sites", SITE)
CONF_PATH = os.path.join(SITE_DIR, "site_config.json")
REPORT_PATH = "/tmp/dr_report.md"

os.chdir(BENCH)
# frappe بيكتب logs/database.log جوه bench_path — لازم المجلدات تكون موجودة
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


def db_exists(name):
    rows = mysql_root(
        "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='%s';" % name
    )
    return rows and rows[0] == "1"


def table_count(db):
    rows = mysql_root(
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='%s';" % db
    )
    return int(rows[0]) if rows else 0


def reinit():
    """نقرا site_config من جديد — الاسترجاع بيغيّر db_name وباسورده."""
    try:
        frappe.destroy()
    except Exception:
        pass
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))
    frappe.connect()
    frappe.set_user("Administrator")
    frappe.conf.enable_database_restore_ui = 1


def run_one(backup_path, timeout=600):
    """بيعمل مستند استرجاع وبيشغّله من نفس المسار اللي زرار الشاشة بيستخدمه
    (enqueue_restore)، وبيستنى النتيجة بمهلة. بيرجع (الحالة، الثواني)."""
    from restore_app.restore_app.doctype.database_restore.database_restore import enqueue_restore

    reinit()
    doc = frappe.get_doc({"doctype": "Database Restore", "database_file": os.path.basename(backup_path)})
    # اسم فريد — النسخة المسترجعة ممكن يكون فيها DR-0001 من نسخة الأمان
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
    while time.time() - started < timeout:
        try:
            frappe.db.rollback()  # نقرا من غير snapshot قديم
            status = frappe.db.get_value("Database Restore", doc.name, "status") or "جاري"
        except Exception:
            # القاعدة بتتبدل أو الاستيراد لسه شغال — نستنى ونحاول تاني
            status = "جاري"
            try:
                reinit()
            except Exception:
                pass
        poll_count = locals().get("poll_count", 0) + 1
        if poll_count % 6 == 0:
            print(
                "::notice::DR %s: %s بعد %.0f ثانية"
                % (doc.name, status, time.time() - started)
            )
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
    return status, elapsed


def main():
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))
    frappe.connect()

    conf_before = read_conf()
    original_db = conf_before.get("db_name")
    print("original db_name =", original_db)
    check(bool(original_db), "site_config فيه db_name")
    check(db_exists(original_db), "القاعدة الأصلية موجودة قبل الاختبار", original_db)

    users_before = mysql_root("SELECT COUNT(*) FROM `%s`.`tabUser`;" % original_db)[0]
    print("tabUser before =", users_before)

    # الزرار متعطّل افتراضيًا — بنفتحه للاختبار
    frappe.conf.enable_database_restore_ui = 1

    backups = sorted(
        glob.glob(os.path.join(SITE_DIR, "private", "backups", "*-database.sql.gz")),
        key=os.path.getmtime,
    )
    check(bool(backups), "فيه نسخة احتياطية على القرص")
    if not backups:
        return
    backup = backups[-1]
    print("backup =", os.path.basename(backup), os.path.getsize(backup), "bytes")

    # ---------- ٠) استرجاع اتقطع في النص: لازم يرجع لوحده ----------
    print("\n== ٠) استرجاع اتقطع في النص ==")
    from restore_app.restore_app.doctype.database_restore.database_restore import (
        _kill_temp_connections,
        recover_if_stuck,
    )

    good_conf = read_conf()
    good_db = good_conf.get("db_name")
    zombie_db = "site1_local_rst_zombie"
    root_pw = "root"
    try:
        with open(os.path.join(BENCH, "sites", "common_site_config.json")) as f:
            root_pw = (json.load(f) or {}).get("root_password") or "root"
    except Exception:
        pass

    import pymysql

    root_conn = pymysql.connect(host="127.0.0.1", user="root", password=root_pw, autocommit=True)
    with root_conn.cursor() as cur:
        cur.execute("CREATE DATABASE IF NOT EXISTS `%s`" % zombie_db)
    zombie = pymysql.connect(host="127.0.0.1", user="root", password=root_pw, database=zombie_db)
    with zombie.cursor() as cur:
        cur.execute("select 1")

    # نعمل كأن الاسترجاع اتقطع: site_config على قاعدة مؤقتة + علامة .pre-restore
    with open(CONF_PATH + ".pre-restore", "w") as f:
        json.dump(good_conf, f)
    bad_conf = dict(good_conf)
    bad_conf["db_name"] = "site1_local_rst_killed"
    with open(CONF_PATH, "w") as f:
        json.dump(bad_conf, f)

    try:
        frappe.destroy()
    except Exception:
        pass
    frappe.init(site=SITE, sites_path=os.path.join(BENCH, "sites"))  # من غير connect

    recovered = recover_if_stuck()
    check(recovered, "الاسترجاع اللي اتقطع اترجّع لوحده", recovered)
    check(read_conf().get("db_name") == good_db, "db_name رجع للأصلي", read_conf().get("db_name"))
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "علامة .pre-restore اتشالت")

    killed = _kill_temp_connections(root_pw)
    print("  اتصالات مؤقتة اتقفلت:", killed)
    try:
        zombie.ping()
        still_open = True
    except Exception:
        still_open = False
    check(not still_open, "الاتصالات السايبة على القاعدة المؤقتة اتقفلت")
    try:
        with root_conn.cursor() as cur:
            cur.execute("DROP DATABASE IF EXISTS `%s`" % zombie_db)
        root_conn.close()
    except Exception:
        pass
    reinit()

    # ---------- أ) استرجاع ناجح ----------
    print("\n== أ) استرجاع ناجح ==")
    status, elapsed = run_one(backup)
    check(elapsed < 900, "الاسترجاع خلص في وقت معقول (أقل من ١٥ دقيقة)", "%.0f ثانية" % elapsed)
    conf_after = read_conf()
    new_db = conf_after.get("db_name")
    check(status in ("نجح", "نجح مع ملاحظات"), "الحالة نجح", status)
    check(new_db and new_db != original_db, "db_name اتحوّل لقاعدة جديدة", new_db)
    if new_db and new_db != original_db:
        check(db_exists(new_db), "القاعدة الجديدة موجودة", new_db)
        check(table_count(new_db) > 50, "القاعدة الجديدة فيها جداول", table_count(new_db))
        users_after = mysql_root("SELECT COUNT(*) FROM `%s`.`tabUser`;" % new_db)[0]
        check(users_after == users_before, "عدد المستخدمين زي ما هو", "%s == %s" % (users_after, users_before))
        check(db_exists(original_db), "القاعدة الأصلية لسه موجودة بعد النجاح", original_db)
    check(conf_after.get("db_password") == conf_before.get("db_password"), "db_password ماتغيّرش")
    check(conf_after.get("encryption_key") == conf_before.get("encryption_key"), "encryption_key ماتغيّرش")
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "ملف .pre-restore اتشال بعد النجاح")

    # ---------- ب) استرجاع فاشل متعمد ----------
    print("\n== ب) استرجاع فاشل متعمد ==")
    bad = os.path.join(SITE_DIR, "private", "backups", "zz-bad-backup-database.sql.gz")
    # نسخة سليمة في الظاهر (بتعدّي التحقق) بس بتفشل في آخر الاستيراد
    with gzip.open(backup, "rb") as src, gzip.open(bad, "wb") as dst:
        while True:
            chunk = src.read(1 << 20)
            if not chunk:
                break
            dst.write(chunk)
        dst.write(b"\nINSERT INTO nosuchtable VALUES (1);\n")
    print("bad backup =", os.path.basename(bad), os.path.getsize(bad), "bytes")

    db_before_bad = read_conf().get("db_name")
    dbs_before = set(mysql_root("SHOW DATABASES;"))
    status, _ = run_one(bad)
    conf_after_bad = read_conf()
    db_after_bad = conf_after_bad.get("db_name")
    dbs_after = set(mysql_root("SHOW DATABASES;"))

    check(status in ("فشل", "الملف غير صالح"), "الحالة فشل", status)
    check(db_after_bad == db_before_bad, "db_name رجع زي ما كان", "%s == %s" % (db_after_bad, db_before_bad))
    check(db_exists(db_before_bad), "قاعدة السايت لسه موجودة بعد الفشل", db_before_bad)
    check(not os.path.exists(CONF_PATH + ".pre-restore"), "ملف .pre-restore اتشال بعد الفشل")
    leftover = sorted(d for d in (dbs_after - dbs_before) if d.startswith("_") or "_rst_" in d)
    check(not leftover, "مفيش قاعدة مؤقتة اتسابت", leftover)
    try:
        os.remove(bad)
    except OSError:
        pass

    # ---------- ب-٢) نسخة ناقصة جداول: تترفض قبل أي لمس ----------
    print("\n== ب-٢) نسخة ناقصة (لازم تترفض قبل اللمس) ==")
    incomplete = os.path.join(SITE_DIR, "private", "backups", "zz-incomplete-database.sql.gz")
    with gzip.open(incomplete, "wb") as f:
        f.write(b"CREATE TABLE tabSingles (x int);\n")
    db_before_inc = read_conf().get("db_name")
    dbs_before_inc = set(mysql_root("SHOW DATABASES;"))
    status, _ = run_one(incomplete)
    check(status in ("فشل", "الملف غير صالح"), "النسخة الناقصة اترفضت", status)
    check(read_conf().get("db_name") == db_before_inc, "db_name ماتغيّرش مع النسخة الناقصة")
    check(set(mysql_root("SHOW DATABASES;")) == dbs_before_inc, "مفيش قاعدة اتلمست مع النسخة الناقصة")
    try:
        os.remove(incomplete)
    except OSError:
        pass

    # ---------- ج) نسخة قديمة حقيقية (زي اللي إبراهيم هينقلها) ----------
    print("\n== ج) استرجاع نسخة قديمة حقيقية ==")
    old_files = sorted(
        glob.glob(os.path.join(SITE_DIR, "private", "backups", "old-*database.sql.gz"))
        + glob.glob(os.path.join(SITE_DIR, "private", "backups", "2026*database.sql.gz")),
        key=os.path.getmtime,
    )
    if not old_files:
        print("SKIP  مفيش نسخة قديمة محمّلة — الاختبار ده بيتشغل لما الـworkflow ينزّل نسخة")
    else:
        old_backup = old_files[0]
        print("old backup =", os.path.basename(old_backup), os.path.getsize(old_backup), "bytes")
        db_before_old = read_conf().get("db_name")
        status, elapsed_old = run_one(old_backup)
        check(elapsed_old < 900, "استرجاع النسخة القديمة خلص في وقت معقول", "%.0f ثانية" % elapsed_old)
        check(status in ("نجح", "نجح مع ملاحظات"), "حالة استرجاع النسخة القديمة", status)

        # بعد الاسترجاع: الخطوات التلقائية لازم تكون بنت الجداول ورتّبت السايدبار وعرّبت
        try:
            import importlib

            mod = importlib.import_module(
                "restore_app.restore_app.doctype.database_restore.database_restore"
            )
            reinit()
            info = mod.verify_after_restore()
            print("  verify:", info)
            check(info.get("tabDatabase Restore", -1) >= 0, "tabDatabase Restore اتبنى بعد migrate", info.get("tabDatabase Restore"))
            check(info.get("tabUser", -1) > 0, "جدول المستخدمين فيه بيانات", info.get("tabUser"))
            check((info.get("Integrations.parent_page") or "") == "", "السايدبار: Integrations.parent_page فاضي", info.get("Integrations.parent_page"))
            check((info.get("language") or "") == "ar", "لغة النظام ar", info.get("language"))
            print("  verify:", info)
            new_db = read_conf().get("db_name")
            check(new_db and new_db != db_before_old, "اتحوّل لقاعدة جديدة للنسخة القديمة", new_db)
            check(db_exists(db_before_old), "القاعدة اللي قبلها لسه موجودة", db_before_old)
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
        if os.path.exists(REPORT_PATH) and os.environ.get("GH_TOKEN"):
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
        publish_report()
        sys.exit(1)
    publish_report()
