#!/usr/bin/env bash
# restore_test.sh — full backup + restore verification. Runs only when restore_test.on exists
# next to this script. Writes a compact summary to stdout (patch log) and /tmp/restore_test.txt
set -uo pipefail

BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"
OUT=/tmp/restore_test.txt
: > "$OUT"
cd "$BENCH_DIR" 2>/dev/null || { echo "RESTORE_TEST no_bench_dir"; exit 0; }

DBPASS="$(grep -m1 '^DBPASS=' "$HOME/erpnext-passwords.txt" 2>/dev/null | cut -d= -f2)"
DBPASS="${DBPASS:-CiDbPass123}"
log(){ echo "$*" >> "$OUT"; echo "$*"; echo "$*" >> /tmp/finstall.txt 2>/dev/null; }
log "RT_BOOT start=$(date -u +%H:%M:%SZ) bench=$BENCH_DIR site=$SITE"

cat > apps/frappe/frappe/restore_test_helper.py <<'PY'
import frappe

NAME = "RESTORE TEST ITEM"


def make_item():
    if frappe.db.exists("Item", {"item_name": NAME}):
        return frappe.db.get_value("Item", {"item_name": NAME}, "name")
    d = frappe.get_doc({"doctype": "Item", "item_name": NAME, "item_group": "Products",
                        "stock_uom": "Nos", "standard_rate": 7})
    d.insert(ignore_permissions=True)
    frappe.db.commit()
    return d.name


def exists_item():
    return bool(frappe.db.exists("Item", {"item_name": NAME}))


def count_items():
    return frappe.db.count("Item")
PY

BEFORE="$(bench --site "$SITE" mariadb -N -e 'select count(*) from `tabItem`' 2>/dev/null | tr -d '[:space:]')"
log "RT_START items_before=${BEFORE:-?}"

T0=$(date +%s)
bench --site "$SITE" backup --with-files > /tmp/rt_backup.log 2>&1
BRC=$?
T1=$(date +%s)
BK="$(ls -t sites/"$SITE"/private/backups/*-database.sql.gz 2>/dev/null | head -1)"
if [ -z "$BK" ]; then
  log "RT_BACKUP_FAIL rc=$BRC no_file"
  tail -5 /tmp/rt_backup.log >> "$OUT"
  exit 0
fi
BASE="${BK%-database.sql.gz}"
DBSIZE="$(du -h "$BK" 2>/dev/null | cut -f1)"
TOTSIZE="$(du -ch "$BASE"-database.sql.gz "$BASE"-files.tar "$BASE"-private-files.tar 2>/dev/null | tail -1 | cut -f1)"
log "RT_BACKUP rc=$BRC secs=$((T1-T0)) db=$DBSIZE total=$TOTSIZE file=$(basename "$BK")"

NEWITEM="$(bench --site "$SITE" execute frappe.restore_test_helper.make_item 2>&1 | tail -1)"
log "RT_AFTER_ITEM created=$NEWITEM"

T2=$(date +%s)
bench --site "$SITE" restore "$BK" \
  --with-public-files "$BASE-files.tar" \
  --with-private-files "$BASE-private-files.tar" \
  --db-root-password "$DBPASS" --yes --force > /tmp/rt_restore.log 2>&1
RRC=$?
T3=$(date +%s)
log "RT_RESTORE rc=$RRC secs=$((T3-T2))"
[ "$RRC" != "0" ] && tail -6 /tmp/rt_restore.log >> "$OUT"

bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
AFTER="$(bench --site "$SITE" mariadb -N -e 'select count(*) from `tabItem`' 2>/dev/null | tr -d '[:space:]')"
HAS_NEW="$(bench --site "$SITE" mariadb -N -e "select count(*) from \`tabItem\` where item_name='RESTORE TEST ITEM'" 2>/dev/null | tr -d '[:space:]')"
TOOLS="$(bench --site "$SITE" mariadb -N -e "select count(*) from \`tabFlow Agent Tool\` where parent='frappe/Flow'" 2>/dev/null | tr -d '[:space:]')"
KEYOK="$(bench --site "$SITE" mariadb -N -e "select case when api_key is null or api_key='' then 0 else 1 end from \`tabFlow Provider\` where name='groq'" 2>/dev/null | tr -d '[:space:]')"
FY="$(bench --site "$SITE" mariadb -N -e "select count(*) from \`tabFiscal Year\`" 2>/dev/null | tr -d '[:space:]')"
log "RT_VERIFY items_after=${AFTER:-?} post_backup_item_present=${HAS_NEW:-?} agent_tools=${TOOLS:-?} groq_key=${KEYOK:-?} fiscal_years=${FY:-?}"
if [ "${HAS_NEW:-1}" = "0" ] && [ "${AFTER:-0}" = "${BEFORE:-x}" ]; then
  log "RT_RESULT ok"
else
  log "RT_RESULT check_manually"
fi
( setsid nohup bench flow-server start >/tmp/rt_flow.log 2>&1 < /dev/null & )
sleep 3
log "RT_SUMMARY backup_secs=$((T1-T0)) db=$DBSIZE total=$TOTSIZE restore_secs=$((T3-T2)) items_before=${BEFORE:-?} items_after=${AFTER:-?} post_item=${HAS_NEW:-?} tools=${TOOLS:-?} key=${KEYOK:-?} fy=${FY:-?} backup_rc=$BRC restore_rc=$RRC"
log "RT_END $(date -u +%H:%M:%SZ)"

# trigger: run the restore test on the next reload
