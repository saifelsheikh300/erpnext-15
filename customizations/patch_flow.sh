#!/usr/bin/env bash
# patch_flow.sh — patches applied after customizations/install_flow.sh on every cycle.
#   1) flow_harness retry: provider 429 / rate_limit is retryable and honours "retry in Xs"
#   2) Flow Agent tools -> 6 (direct SQL; the API refuses: system-generated agent)
#   3) Flow panel: rate-limit notice instead of "Run failed"
set -uo pipefail

BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"
PATCH_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERE2="$PATCH_HERE"
cd "$BENCH_DIR" 2>/dev/null || { echo "PATCH: no bench dir"; exit 0; }
mkdir -p "$BENCH_DIR/sites/$SITE/private/backups" 2>/dev/null || true
echo "BACKUPS_DIR=$([ -d "$BENCH_DIR/sites/$SITE/private/backups" ] && echo ok || echo missing)"

echo "==> patch_flow: plex_theme hooks (stop loading ai_bridge.js globally)"
python3 - <<'PYHOOK'
import glob, os, re

paths = ["apps/plex_theme/plex_theme/hooks.py"] + glob.glob("apps/*/plex_theme/hooks.py")
seen = set()
for p in paths:
    if p in seen or not os.path.isfile(p):
        continue
    seen.add(p)
    s = open(p, encoding="utf-8").read()
    if "ai_bridge.js" not in s:
        print("HOOKS_OK=%s" % p)
        continue
    out = []
    for line in s.splitlines(True):
        if "ai_bridge.js" in line and line.lstrip().startswith("app_include_js"):
            out.append('app_include_js = []\n')
            print("HOOKS_FIXED=%s" % p)
        else:
            out.append(line)
    open(p, "w", encoding="utf-8").write("".join(out))
if not seen:
    print("HOOKS=no-file")
PYHOOK

SP="$(ls -d env/lib/python*/site-packages 2>/dev/null | head -1)"
RETRY="$SP/flow_harness/model/retry.py"

echo "==> patch_flow: flow diag + groq seed (first thing, before anything can fail)"
cat > apps/frappe/frappe/flow_diag.py <<'PYDIAG'
import frappe


def run():
    out = []
    for dt in ("Flow Tool", "Flow Agent", "Flow Provider", "Flow Model"):
        try:
            out.append("%s=%s" % (dt, frappe.db.count(dt)))
        except Exception as e:
            out.append("%s=ERR:%s" % (dt, str(e)[:60]))
    try:
        rows = frappe.get_all("Error Log", fields=["method"], order_by="creation desc", limit=3)
        out.append("last_errors=" + " | ".join([str(r.get("method"))[:80] for r in rows]))
    except Exception as e:
        out.append("errors_read=ERR:%s" % str(e)[:60])
    print("FLOW_DIAG " + " ".join(out))
PYDIAG
flow_diag() { bench --site "$SITE" execute frappe.flow_diag.run 2>&1 | tee -a /tmp/flow_diag.txt | tail -3 || true; }
echo "DIAG_TOP_BEGIN"; flow_diag; echo "DIAG_TOP_END"

cat > apps/frappe/frappe/flow_seed_groq.py <<'PYGROQ'
import os

import frappe

MODELS = {
    "groq": ("openai/gpt-oss-120b", "Groq gpt-oss-120b", 131072),
    "gemini": ("gemini-3.5-flash-lite", "Gemini 3.5 Flash Lite", 1048576),
}


def _seed(provider, key):
    if frappe.db.exists("Flow Provider", provider):
        frappe.db.set_value("Flow Provider", provider, {"enabled": 1, "api_key": key},
                            update_modified=False)
    else:
        frappe.get_doc({"doctype": "Flow Provider", "provider": provider, "enabled": 1,
                        "api_key": key}).insert(ignore_permissions=True)
    model_id, title, window = MODELS[provider]
    name = frappe.db.get_value("Flow Model", {"provider": provider, "model_id": model_id}, "name")
    if name:
        frappe.db.set_value("Flow Model", name, "enabled", 1, update_modified=False)
    else:
        name = frappe.get_doc({"doctype": "Flow Model", "title": title, "enabled": 1,
                               "provider": provider, "model_id": model_id,
                               "context_window": window}).insert(ignore_permissions=True).name
    return name


def run():
    groq = (os.environ.get("GROQ_API_KEY") or "").strip()
    gemini = (os.environ.get("GEMINI_API_KEY") or "").strip()
    if not gemini:
        gemini = (frappe.conf.get("gemini_api_key") or "").strip()
    seeded = {}
    if groq:
        seeded["groq"] = _seed("groq", groq)
    if gemini:
        seeded["gemini"] = _seed("gemini", gemini)
    if not seeded:
        print("SEED=no key in env")
        return
    # Gemini first when it has a key: Groq's free tier runs out of requests per day.
    chosen = seeded.get("gemini") or seeded.get("groq")
    frappe.db.set_value("Flow Agent", "Flow Fast", "model", chosen, update_modified=False)
    frappe.db.commit()
    print("SEED=ok " + " ".join("%s=%s" % (k, v) for k, v in seeded.items()) + " chosen=" + str(chosen))
PYGROQ
echo "GROQ_SEED_RUN_BEGIN"
bench --site "$SITE" execute frappe.flow_seed_groq.run 2>&1 | tee -a /tmp/flow_diag.txt | tail -3 || echo "GROQ_SEED=failed"
echo "GROQ_SEED_RUN_END"

TRANSCRIPT="$(find apps -name transcript.js -path '*flow*' 2>/dev/null | head -1)"

echo "==> patch_flow: retry.py ($RETRY)"
if [ -f "$RETRY" ]; then
python3 - "$RETRY" <<'PY'
import sys, re, py_compile
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
orig = s

if '_RATE_LIMIT_MAX_RETRIES' not in s:
    s = s.replace(
        '_MAX_TRANSIENT_RETRIES = 2',
        '_MAX_TRANSIENT_RETRIES = 2\n# rate-limit (HTTP 429) gets its own, slightly larger budget\n_RATE_LIMIT_MAX_RETRIES = 3',
        1,
    )

old_can = """\t\t\tcan_retry = (
\t\t\t\terror.retryable
\t\t\t\tand error.kind != "auth"
\t\t\t\tand transient_used < _MAX_TRANSIENT_RETRIES
\t\t\t\tand delay <= _RETRY_MAX_PROVIDER_DELAY_SECONDS
\t\t\t)"""
new_can = """\t\t\t_rate_limited = error.kind == "rate_limit"
\t\t\tcan_retry = (
\t\t\t\t(error.retryable or _rate_limited)
\t\t\t\tand error.kind != "auth"
\t\t\t\tand transient_used
\t\t\t\t< (_RATE_LIMIT_MAX_RETRIES if _rate_limited else _MAX_TRANSIENT_RETRIES)
\t\t\t\tand delay <= _RETRY_MAX_PROVIDER_DELAY_SECONDS
\t\t\t)"""
if old_can in s:
    s = s.replace(old_can, new_can, 1)
elif '_rate_limited = error.kind' not in s:
    print("PATCH: can_retry block not found (skipped)")

old_delay = """\tif error.retry_after_seconds is not None:
\t\treturn error.retry_after_seconds"""
new_delay = """\tif error.retry_after_seconds is not None:
\t\treturn error.retry_after_seconds
\thinted = _parse_retry_hint(error.detail)
\tif hinted is not None:
\t\treturn hinted"""
if old_delay in s:
    s = s.replace(old_delay, new_delay, 1)

if 'def _parse_retry_hint' not in s:
    s = s.rstrip() + '''


def _parse_retry_hint(detail: str) -> float | None:
	"""Read a provider's "please retry in 53.09s" hint out of the error text."""
	match = re.search(r"retry in\\s+([0-9]+(?:\\.[0-9]+)?)\\s*s", detail or "", re.IGNORECASE)
	if not match:
		return None
	return min(float(match.group(1)) + 1.0, _RETRY_MAX_PROVIDER_DELAY_SECONDS)
'''

if not re.search(r'^import re$', s, re.M):
    s = s.replace('import random', 'import random\nimport re', 1)

if s != orig:
    open(p, 'w', encoding='utf-8').write(s)
    py_compile.compile(p, doraise=True)
    print("PATCH: retry.py patched")
else:
    print("PATCH: retry.py already patched")
PY

echo "==> patch_flow: model pacing (max 12 model calls/min)"
if [ -f "$RETRY" ]; then
python3 - "$RETRY" <<'PYPACE'
import sys, re, py_compile, hashlib
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
orig = s
helper = '\n\n\nasync def _pace(cancellation: asyncio.Event | None) -> None:\n\tglobal _pacing_last\n\twait = _PACING_MIN_INTERVAL - (time.monotonic() - _pacing_last)\n\tif wait > 0:\n\t\tawait await_with_cancellation(asyncio.sleep(wait), cancellation)\n\t_pacing_last = time.monotonic()\n'
if '_PACING_MIN_INTERVAL' not in s:
    s = s.replace('_MAX_TRANSIENT_RETRIES = 2', '_PACING_MIN_INTERVAL = 5.0\n_pacing_last = 0.0\n_MAX_TRANSIENT_RETRIES = 2', 1)
    if not re.search(r'^import time$', s, re.M):
        s = s.replace('import random', 'import random\nimport time', 1)
    s = s.replace('\t\tattempt_events = start_attempt()', '\t\tawait _pace(cancellation)\n\t\tattempt_events = start_attempt()', 1)
    s = s.rstrip() + helper
if s != orig:
    open(p, 'w', encoding='utf-8').write(s)
    py_compile.compile(p, doraise=True)
    print("PATCH: pacing added")
else:
    print("PATCH: pacing already present")
now = open(p, encoding='utf-8').read()
print("PATCH_VERIFY retry.py sha=%s pacing=%s rl_budget=%s hint=%s" % (
    hashlib.sha256(now.encode()).hexdigest()[:12],
    '_PACING_MIN_INTERVAL' in now,
    '_RATE_LIMIT_MAX_RETRIES' in now,
    '_parse_retry_hint' in now))
PYPACE
fi

echo "==> patch_flow: provider_api pacing + verify file"
PAPI="$SP/flow_harness/model/provider_apis/provider_api.py"
if [ -f "$PAPI" ]; then
python3 - "$PAPI" <<'PYPACE2'
import sys, re, py_compile
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
orig = s
helper = '\n\n_pace_last = 0.0\n\n\nasync def _pace() -> None:\n\tglobal _pace_last\n\timport asyncio as _a, time as _t\n\twait = 5.0 - (_t.monotonic() - _pace_last)\n\tif wait > 0:\n\t\tawait _a.sleep(wait)\n\t_pace_last = _t.monotonic()\n'
if '_pace_last' not in s:
    s = s.replace('\tasync def run(self, request: ModelRequest) -> AsyncIterator[AnyEvent]:\n',
                  '\tasync def run(self, request: ModelRequest) -> AsyncIterator[AnyEvent]:\n\t\tawait _pace()\n', 1)
    s = s.rstrip() + helper
if s != orig:
    open(p, 'w', encoding='utf-8').write(s)
    py_compile.compile(p, doraise=True)
    print("PATCH: provider_api pacing added")
else:
    print("PATCH: provider_api pacing already present")
PYPACE2
fi
mkdir -p apps/frappe/frappe/public
python3 - "$SP" > apps/frappe/frappe/public/patch_verify.txt <<'PYVER'
import sys, os, hashlib
sp = sys.argv[1]
out = []
for rel in ('flow_harness/model/retry.py', 'flow_harness/model/provider_apis/provider_api.py'):
    p = os.path.join(sp, rel)
    if not os.path.exists(p):
        out.append('%s MISSING' % rel); continue
    b = open(p, 'rb').read()
    out.append('%s sha=%s pacing=%s rl_budget=%s hint=%s' % (
        rel, hashlib.sha256(b).hexdigest()[:12],
        b'_PACING_MIN_INTERVAL' in b or b'_pace_last' in b,
        b'_RATE_LIMIT_MAX_RETRIES' in b,
        b'_parse_retry_hint' in b))
print('\n'.join(out))
PYVER
cat apps/frappe/frappe/public/patch_verify.txt
echo "==> patch_flow: which flow_harness is imported"
PYBIN="$(ls -d env/bin/python 2>/dev/null | head -1)"
if [ -z "$PYBIN" ]; then PYBIN="$(ls -d ../env/bin/python 2>/dev/null | head -1)"; fi
if [ -n "$PYBIN" ]; then
  "$PYBIN" -c "import flow_harness.model.retry as r; print('IMPORTED_RETRY', r.__file__); print('IMPORTED_PACE', hasattr(r,'_pace'), getattr(r,'_PACING_MIN_INTERVAL',None))" 2>&1 | tail -3 >> apps/frappe/frappe/public/patch_verify.txt || true
  echo "IMPORTED_SP=$SP" >> apps/frappe/frappe/public/patch_verify.txt
else
  echo "IMPORTED_PY=none" >> apps/frappe/frappe/public/patch_verify.txt
fi
tail -4 apps/frappe/frappe/public/patch_verify.txt
else
  echo "PATCH: retry.py missing"
fi

echo "==> patch_flow: Flow Agent tools -> 6"
bench --site "$SITE" mariadb -e "SET SQL_SAFE_UPDATES=0; DELETE FROM \`tabFlow Agent Tool\` WHERE parent='frappe/Flow' AND tool NOT IN ('frappe/find_doctypes','frappe/describe','frappe/read_records','frappe/run_report','frappe/create','frappe/update'); SELECT COUNT(*) AS tools_left FROM \`tabFlow Agent Tool\` WHERE parent='frappe/Flow';" >/tmp/patch_tools.log 2>&1 || true
tail -4 /tmp/patch_tools.log

echo "==> patch_flow: transcript text ($TRANSCRIPT)"
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
python3 - "$TRANSCRIPT" <<'PYJS'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'items.push({ kind: "notice", key: `n:${entry.seq}`, turnKey: currentTurnKey, text: __("Run failed") })'
new = ('items.push({ kind: "notice", key: `n:${entry.seq}`, turnKey: currentTurnKey, '
       'text: (entry.kind === "rate_limit" || /(^|[^0-9])429([^0-9]|$)/.test(entry.message || "")) '
       '? __("الرد ماوصلش: الموديل مش متاح دلوقتي (429). جرّب تاني بعد شوية.") : __("Run failed") })')
if old in s:
    open(p, 'w', encoding='utf-8').write(s.replace(old, new, 1))
    print("PATCH: transcript.js patched")
elif 'الرد ماوصلش' in s:
    print("PATCH: transcript.js already patched")
else:
    print("PATCH: transcript.js pattern not found")
PYJS
else
  echo "PATCH: transcript.js not found"
fi

echo "==> patch_flow: built bundle text"
BUNDLE="$(ls sites/assets/frappe/dist/flow/frappe.flow.chat.island.*.js 2>/dev/null | head -1)"
if [ -n "$BUNDLE" ]; then
python3 - "$BUNDLE" <<'PYB'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'text:Z(`Run failed`)})'
new = ('text:(t.kind===`rate_limit`||/429/.test(t.message||``))'
       '?Z(`\u0627\u0644\u0631\u062f \u0645\u0627\u0648\u0635\u0644\u0634: \u0627\u0644\u0645\u0648\u062f\u064a\u0644 \u0645\u0634 \u0645\u062a\u0627\u062d \u062f\u0644\u0648\u0642\u062a\u064a (429). \u062c\u0631\u0651\u0628 \u062a\u0627\u0646\u064a \u0628\u0639\u062f \u0634\u0648\u064a\u0629.`):Z(`Run failed`)})')
if 'rate_limit`||/429/' in s:
    print("PATCH: bundle already patched")
elif old in s:
    s = s.replace(old, new)
    print("PATCH: bundle patched", p)
else:
    print("PATCH: bundle pattern not found")

# Live updates: never let a missing room ack stop the panel. Subscribe for events when
# the relay answers, and always fall back to the 4s log re-fetch below.
import re
m = re.search(r'function (\w+)\(\)\{return new \w+\(403,Z\(`Live updates are unavailable', s)
if m:
    fn = m.group(1)
    old_call = 'if(!await this.subscribe())throw %s();' % fn
    if old_call in s:
        s = s.replace(old_call, 'await this.subscribe();')
        print('PATCH: live-update subscribe no longer blocks')
    elif 'await this.subscribe();' in s:
        print('PATCH: live-update subscribe already patched')
    else:
        print('PATCH: live-update subscribe call not found')
else:
    print('PATCH: live-update error fn not found')

# Live updates fallback: with no event for 4s, re-fetch the log (resync) so the panel
# still shows the reply when socket events are missed.
old_next = ('next(){return this.queue.length?Promise.resolve(this.queue.shift()):'
            'this.closed?Promise.resolve(null):new Promise(e=>this.waiting=e)}')
new_next = ('next(){if(this.queue.length)return Promise.resolve(this.queue.shift());'
            'if(this.closed)return Promise.resolve(null);return new Promise(e=>{this.waiting=e,'
            'setTimeout(()=>{this.waiting===e&&(this.waiting=null,e({kind:"resync"}))},4000)})}')
if old_next in s:
    s = s.replace(old_next, new_next)
    print('PATCH: live-update poll')
elif 'kind:"resync"}' in s:
    print('PATCH: live-update poll already patched')
else:
    print('PATCH: live-update poll pattern not found')

open(p, 'w', encoding='utf-8').write(s)
PYB
else
  echo "PATCH: bundle not found"
fi

echo "==> patch_flow: fiscal year + default"
FY=$(date +%Y)
bench --site "$SITE" mariadb -e "INSERT IGNORE INTO \`tabFiscal Year\` (name, year, year_start_date, year_end_date, creation, modified, owner, modified_by) VALUES ('$FY','$FY','$FY-01-01','$FY-12-31',NOW(),NOW(),'Administrator','Administrator');" >/tmp/patch_fy.log 2>&1 || true
bench --site "$SITE" mariadb -e "INSERT INTO \`tabSingles\` (doctype, field, value) VALUES ('Global Defaults','default_fiscal_year','$FY') ON DUPLICATE KEY UPDATE value='$FY';" >>/tmp/patch_fy.log 2>&1 || true
bench --site "$SITE" mariadb -e "SELECT name, year_start_date, year_end_date FROM \`tabFiscal Year\` ORDER BY name DESC LIMIT 2;" >>/tmp/patch_fy.log 2>&1 || true
tail -4 /tmp/patch_fy.log

echo "==> patch_flow: remove the old reload-based poll script"
rm -f apps/frappe/frappe/public/js/flow_live_poll.js
python3 - <<'PYCLEAN'
import glob, io, re
def edit(p, fn):
    try:
        s = io.open(p, encoding='utf-8').read()
    except OSError:
        return
    n = fn(s)
    if n != s:
        io.open(p, 'w', encoding='utf-8').write(n)
        print('CLEANED', p)
edit('apps/frappe/frappe/hooks.py', lambda s: re.sub(
    r'\n+# (flow live poll fallback|FLOW_POLL_WEBJS_V1)[^\n]*(\n[^#\n][^\n]*)+', '', s))
for p in glob.glob('apps/frappe/frappe/www/flow/index.html'):
    edit(p, lambda s: re.sub(r'<script src="/assets/frappe/js/flow_live_poll\.js[^"]*" defer></script>\n?', '', s))
for p in glob.glob('sites/assets/frappe/dist/flow/frappe.flow.chat.island.*.js') + ['apps/frappe/frappe/public/js/flow_nav_button.js']:
    edit(p, lambda s: s.split('\n/*flow-live-poll*/')[0])
PYCLEAN

echo "==> patch_flow: live run errors in Arabic"
python3 - <<'PYERR'
import glob, io
old = 'V(i(a.error.message),1)'
new = ('V(i(a.error.kind===`rate_limit`?`الموديل مشغول أو الطلب أكبر من حده. استنى دقيقة وجرّب تاني.`'
       ':a.error.kind===`auth`?`مزوّد الموديل رفض المفتاح. راجع إعدادات المزوّد.`'
       ':`الطلب فشل: `+(a.error.message||``)),1)')
for p in glob.glob('sites/assets/frappe/dist/flow/frappe.flow.chat.island.*.js'):
    s = io.open(p, encoding='utf-8').read()
    if old in s:
        io.open(p, 'w', encoding='utf-8').write(s.replace(old, new, 1))
        print('PATCH: error text patched')
    elif new in s:
        print('PATCH: error text already patched')
    else:
        print('PATCH: error text pattern not found')
PYERR

echo "==> patch_flow: realtime (socketio 9000 + proxy 8080)"
bash "$PATCH_HERE/realtime/start_realtime.sh" "$PWD" "$SITE" || echo "PATCH: REALTIME OFF"

echo "==> patch_flow: realtime diagnostics"
python3 - <<'PYRT'
import json
for p in ('sites/site1.local/site_config.json','sites/common_site_config.json'):
    try:
        d=json.load(open(p))
        print("RT_CFG %s socketio_port=%s redis_cache=%s redis_queue=%s" % (p, d.get('socketio_port'), d.get('redis_cache'), d.get('redis_queue')))
    except Exception as e:
        print("RT_CFG %s err=%s" % (p, e))
PYRT
sudo journalctl -u erpnext-socketio -n 40 --no-pager 2>/dev/null | grep -iE 'error|unauthor|403|denied' | tail -6
tail -40 logs/socketio.log 2>/dev/null | grep -iE 'error|unauthor|403|denied' | tail -6

echo "==> patch_flow: flow server process probe"
ps -eo pid,lstart,cmd 2>/dev/null | grep -E 'flow_harness|flow[-_ ]server' | grep -v grep | head -3 >> apps/frappe/frappe/public/patch_verify.txt || true
date -u +'NOW_UTC=%Y-%m-%dT%H:%M:%SZ' >> apps/frappe/frappe/public/patch_verify.txt

echo "==> patch_flow: agent instruction (no raw SQL)"
cat > /tmp/flow_ins.sql <<'SQLX'
UPDATE `tabFlow Agent`
SET instructions = CONCAT(COALESCE(instructions,''), '\n\nNEVER write raw SQL. read_records takes a DocType NAME, not a table name: read_records(doctype="UOM", fields=["name"], filters={}). Table names like tabUOM or tabItem Group fail. If a call fails with Invalid DocType, call find_doctypes first, then read_records with the DocType name.')
WHERE name='frappe/Flow' AND (instructions IS NULL OR instructions NOT LIKE '%NEVER write raw SQL%');
UPDATE `tabFlow Agent`
SET instructions = CONCAT(COALESCE(instructions,''), '\n\nWhen you create an Item, set item_code to the exact name the user said (for example item_code="قبعة صوف") and item_name to the same text, and leave naming_series empty so the item code is the user\'s name, not a series number.')
WHERE name='frappe/Flow' AND (instructions IS NULL OR instructions NOT LIKE '%set item_code to the exact name%');
UPDATE `tabFlow Agent`
SET instructions = CONCAT(COALESCE(instructions,''), '\n\nTo find an item, call read_records ONCE with doctype="Item" and filters={"item_name": "<name>"}. Do not call find_doctypes first. If it returns a record, update it instead of creating a new one. When creating an Item, always send item_code equal to the item name in the same create call.')
WHERE name='frappe/Flow' AND (instructions IS NULL OR instructions NOT LIKE '%call read_records ONCE%');
SQLX
bench --site "$SITE" mariadb < /tmp/flow_ins.sql >/tmp/flow_ins.log 2>&1 || true
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
bench --site "$SITE" mariadb -e "SELECT LOCATE('NEVER write raw SQL', instructions) AS has_line FROM \`tabFlow Agent\` WHERE name='frappe/Flow';" >> apps/frappe/frappe/public/patch_verify.txt 2>&1 || true

echo "==> patch_flow: server-side item guard (no duplicates, code = name)"
cat > apps/frappe/frappe/flow_guard.py <<'PYGUARD'
import frappe
from frappe import _

PF = 'custom_code_prefix'


def _ensure_field():
	if not frappe.db.exists('Custom Field', 'Item Group-' + PF):
		from frappe.custom.doctype.custom_field.custom_field import create_custom_field
		create_custom_field('Item Group', {'fieldname': PF, 'label': 'Code Prefix (2 digits)',
						   'fieldtype': 'Data', 'insert_after': 'parent_item_group'})


ROOT_CODES = {'Products': '01', 'Services': '02'}


def _siblings(parent):
	"""أخوات المجموعة فقط: أولاد نفس الأب (أو الجذور لو مفيش أب)."""
	if parent:
		return frappe.get_all('Item Group', filters={'parent_item_group': parent},
				      fields=['name', PF], order_by='creation asc', limit=200)
	return frappe.get_all('Item Group', filters={'parent_item_group': ('is', 'not set')},
			      fields=['name', PF], order_by='creation asc', limit=200)


def _next_prefix(name, parent):
	# الجذور الأساسية ليها كود ثابت مهما كان ترتيب الإنشاء
	_root = (not parent) or (parent == "All Item Groups")
	if _root and name in ROOT_CODES:
		frappe.db.set_value('Item Group', name, PF, ROOT_CODES[name], update_modified=False)
		return ROOT_CODES[name]
	used = set()
	for g in _siblings(parent):
		if g.get('name') == name:
			continue
		v = (g.get(PF) or '').strip()
		if v.isdigit():
			used.add(int(v))
	if _root:
		# مايحجزش كود جذور ثابتة باسم تاني
		for fixed in ROOT_CODES.values():
			used.add(int(fixed))
	n = 1
	while n in used:
		n += 1
	pref = '%02d' % n
	frappe.db.set_value('Item Group', name, PF, pref, update_modified=False)
	return pref


def _prefix_of(group):
	row = frappe.db.get_value('Item Group', group, ['name', 'parent_item_group', PF], as_dict=True)
	if not row:
		return None
	v = (row.get(PF) or '').strip()
	if v.isdigit() and len(v) == 2:
		return v
	return _next_prefix(row['name'], row.get('parent_item_group'))


def _chain(group):
	out, cur, guard = [], group, 0
	while cur and guard < 10:
		out.append(cur)
		cur = frappe.db.get_value('Item Group', cur, 'parent_item_group')
		guard += 1
	out.reverse()
	return out


def _default_child(parent):
	label = 'عام - ' + parent
	if frappe.db.exists('Item Group', label):
		return label
	d = frappe.get_doc({'doctype': 'Item Group', 'item_group_name': label,
			    'parent_item_group': parent})
	d.insert(ignore_permissions=True)
	return d.name


def item_naming(doc, method=None):
	"""8-digit hierarchical item code: main(2) + sub(2) + item(4)."""
	try:
		if frappe.db.get_default('item_naming_by') != 'Item Code':
			frappe.db.set_default('item_naming_by', 'Item Code')
	except Exception:
		pass
	code = (doc.get('item_code') or '').strip()
	name = (doc.get('item_name') or '').strip()
	user_code = bool(code) and code != name and not code.startswith('STO-ITEM-')
	if user_code:
		return
	group = (doc.get('item_group') or '').strip()
	if not group:
		frappe.throw(_('حدد الفئة (Item Group) قبل الحفظ عشان نولّد كود الصنف.'))
	_ensure_field()
	chain = [g for g in _chain(group) if g != 'All Item Groups']
	if len(chain) < 2:
		# فئة رئيسية: ننزل لفئة فرعية افتراضية جواها بدل ما نرفض الحفظ
		root = chain[0] if chain else (group or 'Products')
		sub = _default_child(root)
		doc.item_group = sub
		chain = [root, sub]
	p1 = _prefix_of(chain[0])
	p2 = _prefix_of(chain[-1])
	if not (p1 and p2):
		frappe.throw(_('مش قادر أحدد بادئة رقمية للفئة «{0}».').format(group))
	base = p1 + p2
	rows = frappe.get_all('Item', filters={'item_code': ['like', base + '%']}, pluck='item_code', limit=20000)
	mx = 0
	for c in rows:
		c = str(c or '')
		if len(c) == 8 and c.isdigit() and c.startswith(base):
			mx = max(mx, int(c[4:]))
	doc.item_code = '%s%04d' % (base, mx + 1)
	doc.set('naming_series', '')


def item_guard(doc, method=None):
	"""Stop duplicate items."""
	check = (doc.get('item_name') or doc.get('item_code') or '').strip()
	if check:
		dup = frappe.db.get_value('Item', {'item_name': check}, 'name')
		if dup and dup != doc.name:
			frappe.throw(_('يوجد صنف بنفس الاسم بالفعل: {0} — عدّل الموجود بدل إنشاء صنف جديد.').format(dup))
PYGUARD
python3 - <<'PYGUARDHOOK'
p = 'apps/frappe/frappe/hooks.py'
s = open(p, encoding='utf-8').read()
if 'FLOW_GUARD_HOOKS_V2' not in s:
    s = s.rstrip() + """

# FLOW_GUARD_HOOKS_V2: duplicate guard + hierarchical item code
doc_events = dict(globals().get("doc_events", {}))
_item_events = dict(doc_events.get("Item", {}))
_item_events["validate"] = "frappe.flow_guard.item_guard"
_item_events["before_naming"] = "frappe.flow_guard.item_naming"
doc_events["Item"] = _item_events
"""
    open(p, 'w', encoding='utf-8').write(s)
    import py_compile
    py_compile.compile(p, doraise=True)
    py_compile.compile('apps/frappe/frappe/flow_guard.py', doraise=True)
    print("PATCH: item guard registered v2")
else:
    print("PATCH: item guard already registered v2")
PYGUARDHOOK
echo "==> patch_flow: kill stale flow server before restart"
pkill -f 'flow_harness.cli.main' >/dev/null 2>&1 || true
sleep 1
echo "==> patch_flow: restart flow server + cache"
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
bench flow-server restart >/tmp/patch_flowrestart.log 2>&1 || true
sleep 2
( setsid nohup bench flow-server start >/tmp/patch_flowstart.log 2>&1 < /dev/null & )
sleep 3
bench flow-server status 2>&1 | head -3
echo "PATCH_DONE"

echo "==> patch_flow: item naming = item_code (docname is the user's name)"
bench --site "$SITE" mariadb -e "SET SQL_SAFE_UPDATES=0; UPDATE \`tabSingles\` SET value='Item Code' WHERE doctype='Stock Settings' AND field='item_naming_by'; UPDATE \`tabDefaultValue\` SET defvalue='Item Code' WHERE defkey='item_naming_by'; DELETE FROM \`tabDefaultValue\` WHERE defkey='item_naming_by'; INSERT INTO \`tabDefaultValue\` (name,creation,modified,modified_by,owner,docstatus,idx,parent,parentfield,parenttype,defkey,defvalue) VALUES ('item_naming_by',NOW(),NOW(),'Administrator','Administrator',0,0,'__default','defaults','__default','item_naming_by','Item Code');" >/tmp/patch_naming.log 2>&1 || true
bench --site "$SITE" mariadb -e "SELECT field, value FROM \`tabSingles\` WHERE doctype='Stock Settings' AND field='item_naming_by'; SELECT defkey, defvalue FROM \`tabDefaultValue\` WHERE defkey='item_naming_by';" >>/tmp/patch_naming.log 2>&1 || true
tail -5 /tmp/patch_naming.log
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
pkill -f 'flow_harness.cli.main' >/dev/null 2>&1 || true
sleep 1
( setsid nohup bench flow-server start >/tmp/patch_flowstart.log 2>&1 < /dev/null & )
sleep 3
bench flow-server status 2>&1 | head -3
echo "PATCH_DONE_NAMING"

echo "==> patch_flow: restore test (embedded; runs when RESTORE_RUN changes)"
RESTORE_RUN="${RESTORE_RUN:-}"   # empty = never run the restore test on a real install
echo "DIAG_BEFORE_RESTORE_BEGIN"; flow_diag; echo "DIAG_BEFORE_RESTORE_END"
if [ -n "${RESTORE_RUN:-}" ] && [ "$RESTORE_RUN" != "$(cat /tmp/restore_test.done 2>/dev/null)" ]; then
  echo "$RESTORE_RUN" > /tmp/restore_test.done
  cat > /tmp/restore_test_local.sh <<'RTSHEOF'
# restore_test.sh — full backup + restore verification. Runs only when restore_test.on exists
# next to this script. Writes a compact summary to stdout (patch log) and /tmp/restore_test.txt
set -uo pipefail

BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"
OUT=/tmp/restore_test.txt
: > "$OUT"
cd "$BENCH_DIR" 2>/dev/null || { echo "RESTORE_TEST no_bench_dir"; exit 0; }

DBPASS="$(grep -m1 '^DBPASS=' "$HOME/erpnext-passwords.txt" 2>/dev/null | cut -d= -f2)"
DBPASS="${DBPASS:-$(openssl rand -hex 12)}"   # never a fixed password in the repo
log(){ echo "$*" >> "$OUT"; echo "$*"; echo "$*" >> /tmp/finstall.txt 2>/dev/null; }
log "RT_BOOT start=$(date -u +%H:%M:%SZ) bench=$BENCH_DIR site=$SITE"

cat > apps/frappe/frappe/restore_test_helper.py <<'PY'
import frappe

import os
NAME = os.environ.get("RT_ITEM") or "RESTORE TEST ITEM"


def make_item():
    pass  # always create a fresh item so the code is new
    d = frappe.get_doc({"doctype": "Item", "item_name": NAME, "item_group": "Products",
                        "stock_uom": "Nos", "standard_rate": 7})
    d.insert(ignore_permissions=True)
    frappe.db.commit()
    return d.name


def exists_item():
    return bool(frappe.db.exists("Item", {"item_name": NAME}))


def count_items():
    return frappe.db.count("Item")


def exists_named():
    import os
    n = os.environ.get("RT_ITEM") or "RESTORE TEST ITEM"
    return bool(frappe.db.exists("Item", {"item_name": n}))
PY

RT_ITEM="RT-$(date +%Y%m%d-%H%M%S)"; export RT_ITEM
BEFORE="$(bench --site "$SITE" execute frappe.restore_test_helper.count_items 2>/dev/null | tail -1 | tr -d '[:space:]')"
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
log "RT_ITEM_NAME $RT_ITEM created=$NEWITEM"
log "RT_AFTER_ITEM created=$NEWITEM"

T2=$(date +%s)
bench --site "$SITE" restore "$BK" \
  --with-public-files "$BASE-files.tar" \
  --with-private-files "$BASE-private-files.tar" \
  --db-root-username root --db-root-password "$DBPASS" --non-interactive --force > /tmp/rt_restore.log 2>&1
RRC=$?
T3=$(date +%s)
log "RT_RESTORE rc=$RRC secs=$((T3-T2))"
[ "$RRC" != "0" ] && head -12 /tmp/rt_restore.log >> "$OUT"

sleep 5
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
AFTER="$(bench --site "$SITE" execute frappe.restore_test_helper.count_items 2>/dev/null | tail -1 | tr -d '[:space:]')"
HAS_NEW="$(bench --site "$SITE" execute frappe.db.exists --args "[\"Item\",\"$NEWITEM\"]" 2>/dev/null | tail -1 | tr -d '[:space:]')"
TOOLS="$(bench --site "$SITE" mariadb -N -e "select count(*) from \`tabFlow Agent Tool\` where parent='frappe/Flow'" 2>/dev/null | tr -d '[:space:]')"
KEYOK="$(bench --site "$SITE" mariadb -N -e "select case when api_key is null or api_key='' then 0 else 1 end from \`tabFlow Provider\` where name='groq'" 2>/dev/null | tr -d '[:space:]')"
FY="$(bench --site "$SITE" mariadb -N -e "select count(*) from \`tabFiscal Year\`" 2>/dev/null | tr -d '[:space:]')"
log "RT_VERIFY items_after=${AFTER:-?} post_backup_item_present=${HAS_NEW:-?} agent_tools=${TOOLS:-?} groq_key=${KEYOK:-?} fiscal_years=${FY:-?}"
if { [ -z "${HAS_NEW:-}" ] || [ "${HAS_NEW:-}" = "None" ]; } && [ "${AFTER:-0}" = "${BEFORE:-x}" ]; then
  log "RT_RESULT ok"
else
  log "RT_RESULT check_manually"
fi
( setsid nohup bench flow-server start >/tmp/rt_flow.log 2>&1 < /dev/null & )
sleep 3
log "RT_SUMMARY backup_secs=$((T1-T0)) db=$DBSIZE total=$TOTSIZE restore_secs=$((T3-T2)) items_before=${BEFORE:-?} items_after=${AFTER:-?} post_item=${HAS_NEW:-?} tools=${TOOLS:-?} key=${KEYOK:-?} fy=${FY:-?} backup_rc=$BRC restore_rc=$RRC"
log "RT_END $(date -u +%H:%M:%SZ)"

# trigger: run the restore test on the next reload
RTSHEOF
  bash /tmp/restore_test_local.sh "$BENCH_DIR" "$SITE" 2>&1 | tail -20
else
  echo "RESTORE_TEST skipped (RESTORE_RUN=$RESTORE_RUN)"
fi
echo "DIAG_AFTER_RESTORE_BEGIN"; flow_diag; echo "DIAG_AFTER_RESTORE_END"
if false; then
  [ -f /tmp/restore_test.txt ] && tail -20 /tmp/restore_test.txt
fi

echo "==> patch_flow: setup complete (v15 reads the flag on Installed Application, not System Settings)"
bench --site "$SITE" execute frappe.db.set_single_value --args '["System Settings","setup_complete",1]' > /tmp/patch_setup.log 2>&1 || true
cat > apps/frappe/frappe/flow_company.py <<'PYCO'
import os, re, frappe


def _flags():
    fixed = []
    for row in frappe.get_all("Installed Application", fields=["name", "app_name"]):
        frappe.db.set_value("Installed Application", row.name, "is_setup_complete", 1,
                            update_modified=False)
        fixed.append(row.app_name)
    frappe.db.set_single_value("System Settings", "setup_complete", 1)
    try:
        frappe.db.set_default("desktop:home_page", "workspace")
    except Exception:
        pass
    frappe.db.commit()
    return ",".join(sorted(x for x in fixed if x))


def run():
    if frappe.db.count("Company"):
        _flags()
        return "COMPANY_EXISTS=%s" % frappe.db.count("Company")
    pw = ""
    try:
        txt = open(os.path.expanduser("~/erpnext-passwords.txt")).read()
        m = re.search(r"^ADMINPASS=(.*)$", txt, re.M)
        pw = m.group(1).strip() if m else ""
    except Exception:
        pass
    import datetime
    yr = datetime.date.today().year
    lang = frappe.db.get_value("Language", "ar", "language_name") or "Arabic"
    args = {
        "language": lang, "email": "admin@example.com", "full_name": "Administrator",
        "password": pw, "country": "Egypt", "timezone": "Africa/Cairo",
        "currency": "EGP", "chart_of_accounts": "Standard", "domain": "Distribution",
        "fy_start_date": "%d-01-01" % yr, "fy_end_date": "%d-12-31" % yr,
        "company_name": "\u0627\u0644\u0634\u0631\u0642\u0627\u0648\u064a",
        "company_abbr": "\u0627",
    }
    # لو الأعلام مضبوطة والشركة ناقصة، صفّرها عشان setup_complete ما ترجع فورًا
    for row in frappe.get_all("Installed Application", fields=["name"]):
        frappe.db.set_value("Installed Application", row.name, "is_setup_complete", 0,
                            update_modified=False)
    frappe.db.commit()
    from frappe.desk.page.setup_wizard.setup_wizard import setup_complete
    try:
        setup_complete(args)
    except Exception as e:
        return "COMPANY_FAIL=%s" % str(e)[:200]
    frappe.db.commit()
    _flags()
    return "COMPANY_OK count=%s" % frappe.db.count("Company")


PYCO
bench --site "$SITE" execute frappe.flow_company.run 2>&1 | tail -3
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
echo "SETUP_COMPLETE=$(bench --site "$SITE" execute frappe.db.get_single_value --args '["System Settings","setup_complete"]' 2>/dev/null | tail -1 | tr -d '[:space:]')"
echo "SETUP_APPS=$(bench --site "$SITE" execute frappe.get_all --args '["Installed Application",{"fields":["app_name","is_setup_complete"]}]' 2>/dev/null | tail -1)"
tail -2 /tmp/patch_setup.log

echo "==> patch_flow: default approval mode = Auto-approve (agent acts, no gate)"
SESSION_PY="$(ls apps/frappe/frappe/flow/lib/session.py 2>/dev/null | head -1)"
[ -n "$SESSION_PY" ] || SESSION_PY="$(ls "$SP/frappe/flow/lib/session.py" 2>/dev/null | head -1)"
if [ -n "$SESSION_PY" ]; then
python3 - "$SESSION_PY" <<'PYAPP'
import sys, py_compile
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'else approval_mode or "Auto",'
new = 'else approval_mode or "Auto-approve",'
if new in s:
    print("PATCH: approval default already Auto-approve")
elif old in s:
    s = s.replace(old, new, 1)
    open(p, 'w', encoding='utf-8').write(s)
    print("PATCH: approval default -> Auto-approve")
else:
    print("PATCH: approval default pattern not found")
py_compile.compile(p, doraise=True)
PYAPP
else
  echo "PATCH: session.py not found"
fi

echo "==> patch_flow: seed demo items (only when the site has none)"
cat > apps/frappe/frappe/flow_seed_items.py <<'PYITEMS'
import frappe

GROUPS = [("إلكترونيات", "Products"), ("ملحقات", "Products"), ("خدمات فنية", "Services")]
DEMO = [
    ("شاحن لاسلكي", "إلكترونيات", 250),
    ("سماعة بلوتوث", "إلكترونيات", 950),
    ("كابل USB-C", "ملحقات", 75),
    ("حافظة موبايل", "ملحقات", 120),
    ("تركيب شبكة", "خدمات فنية", 600),
    ("صيانة لابتوب", "خدمات فنية", 400),
]


def _group(label, parent):
    if frappe.db.exists("Item Group", label):
        return label
    doc = frappe.get_doc({"doctype": "Item Group", "item_group_name": label,
                          "parent_item_group": parent})
    doc.insert(ignore_permissions=True)
    return doc.name


def run():
    import os
    seed = os.environ.get("SEED_DEMO_ITEMS", "1") != "0"
    for label, parent in GROUPS:
        _group(label, parent)
    if not seed:
        frappe.db.commit()
        return "ITEMS_SEED_DISABLED groups=%s items=%s" % (
            frappe.db.count("Item Group"), frappe.db.count("Item"))
    have = frappe.db.count("Item")
    if have:
        return "ITEMS_SKIP have=%s" % have
    made = 0
    for name, group, rate in DEMO:
        if frappe.db.exists("Item", {"item_name": name}):
            continue
        doc = frappe.get_doc({
            "doctype": "Item", "item_name": name, "item_group": group,
            "stock_uom": "Nos", "standard_rate": rate,
        })
        doc.insert(ignore_permissions=True)
        made += 1
    frappe.db.commit()
    return "ITEMS_SEEDED=%s total=%s" % (made, frappe.db.count("Item"))
PYITEMS
bench --site "$SITE" execute frappe.flow_seed_items.run 2>&1 | tail -3

echo "==> patch_flow: sync flow builtins (system agent + imported tools)"
bench --site "$SITE" execute frappe.flow.lib.agent.sync_agents > /tmp/flow_sync.log 2>&1 || true
bench --site "$SITE" execute frappe.flow.lib.agent.sync_tools >> /tmp/flow_sync.log 2>&1 || true
tail -6 /tmp/flow_sync.log
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true

echo "==> patch_flow: seed flow builtins + default agent if missing"
flow_q() { bench --site "$SITE" mariadb -e "SELECT $1;" 2>/dev/null | tail -1 | tr -d '[:space:]'; }
flow_q_retry() { local v=""; local i=0; while [ $i -lt 6 ]; do v=$(flow_q "$1"); [ -n "$v" ] && break; i=$((i+1)); sleep 3; done; printf '%s' "$v"; }
FT=$(flow_q_retry "COUNT(*) FROM \`tabFlow Tool\`")
if [ "${FT:-x}" = "0" ]; then
  bench --site "$SITE" execute frappe.flow.v15_install.post_install >/tmp/flow_seed.log 2>&1 || true
  tail -3 /tmp/flow_seed.log
  bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
  FT=$(flow_q_retry "COUNT(*) FROM \`tabFlow Tool\`")
fi
FA=$(flow_q_retry "COUNT(*) FROM \`tabFlow Agent\`")
echo "FLOW_SEED tools=${FT:-?} agents=${FA:-?}"

echo "==> patch_flow: default agent = Flow Fast (light) + seed it if missing"
bench --site "$SITE" mariadb -e "INSERT INTO \`tabFlow Agent\` (name,title,enabled,is_system_generated,model,max_iterations,token_budget,session_retention_days,public,instructions,owner,modified_by,creation,modified,docstatus,idx) SELECT 'Flow Fast','Flow Fast',1,0,(SELECT name FROM \`tabFlow Model\` WHERE enabled=1 AND IFNULL(embedding,0)=0 ORDER BY (provider='gemini') DESC, creation ASC LIMIT 1),8,0,30,1,'أنت وكيل ERPNext. المستخدم بيكلمك بالعربي المصري. لما يطلب صنف: استخدم read_records مرة واحدة على Item للبحث بالاسم، ولو مش موجود استخدم create على Item بـ item_name وitem_group وstock_uom=Nos وstandard_rate. متكتبش SQL خام. بعد الإنشاء قول كود الصنف اللي رجع في name. ردودك قصيرة وبالعربي.','Administrator','Administrator',NOW(),NOW(),0,0 FROM DUAL WHERE NOT EXISTS (SELECT 1 FROM \`tabFlow Agent\` WHERE name='Flow Fast');" >/dev/null 2>&1 || echo "WARN: flow fast agent insert"
bench --site "$SITE" mariadb -e "INSERT INTO \`tabFlow Agent Tool\` (name,creation,modified,owner,modified_by,docstatus,idx,parent,parentfield,parenttype,tool) SELECT CONCAT('FAST-',t.slug),NOW(),NOW(),'Administrator','Administrator',0,t.i,'Flow Fast','tools','Flow Agent',t.slug FROM (SELECT 'frappe/find_doctypes' AS slug,1 AS i UNION ALL SELECT 'frappe/describe',2 UNION ALL SELECT 'frappe/read_records',3 UNION ALL SELECT 'frappe/run_report',4 UNION ALL SELECT 'frappe/create',5 UNION ALL SELECT 'frappe/update',6) t WHERE NOT EXISTS (SELECT 1 FROM \`tabFlow Agent Tool\` x WHERE x.parent='Flow Fast' AND x.tool=t.slug);" >/dev/null 2>&1 || echo "WARN: flow fast tools insert"
for APIF in apps/frappe/frappe/flow/api/api.py "$SP/frappe/flow/api/api.py"; do
python3 - "$APIF" <<'PYDEF'
import sys, io
p = sys.argv[1]
try:
    s = io.open(p, encoding='utf-8').read()
except Exception:
    print('PATCH: api.py not found at ' + p); raise SystemExit(0)
if 'FLOW_FAST_DEFAULT' in s:
    print('PATCH: default agent already patched'); raise SystemExit(0)
old = '"default_agent": next((a.name for a in agents if a.name == ASSISTANT_AGENT_NAME), None),'
new = '"default_agent": ("Flow Fast" if any(a.name == "Flow Fast" for a in agents) else next((a.name for a in agents if a.name == ASSISTANT_AGENT_NAME), None)),  # FLOW_FAST_DEFAULT'
if old not in s:
    print('PATCH: default_agent line not found in ' + p); raise SystemExit(0)
io.open(p, 'w', encoding='utf-8').write(s.replace(old, new, 1))
print('PATCH: default agent = Flow Fast in ' + p)
PYDEF
done
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
FASTN=$(flow_q_retry "COUNT(*) FROM \`tabFlow Agent\` WHERE name='Flow Fast'")
FASTT=$(flow_q_retry "COUNT(*) FROM \`tabFlow Agent Tool\` WHERE parent='Flow Fast'")
echo "FLOW_FAST agent=${FASTN:-?} tools=${FASTT:-?}"

echo "==> patch_flow: Flow Fast accuracy rules (exact name, search first, ask)"
cat > /tmp/flow_rules.sql <<'SQLR'
UPDATE `tabFlow Agent`
SET instructions = CONCAT(COALESCE(instructions,''), '\n\nقواعد الدقة (إلزامية):\n1) اقرأ الاسم الحقيقي من رسالة المستخدم حرفيًا قبل أي قراءة أو كتابة. لو الاسم مش واضح أو فيه أكتر من احتمال، اسأل سؤال واحد قصير قبل أي إنشاء أو تعديل.\n2) قبل أي إنشاء: ابحث الأول بـ read_records على Item بـ filters=''{"item_name": "<الاسم>"}''. لو الصنف موجود، عدّله بـ update ومتعملش صنف جديد أبدًا.\n3) ممنوع تخترع بيانات: أي رقم أو سعر أو اسم مش موجود في رسالة المستخدم أو في نتيجة read_records، اسأل عنه بدل ما تخمّنه.\n4) بيانات الشركة (الاسم، العملة، السنة المالية) اقرأها من read_records على Company بدل ما تسأل المستخدم عنها.\n5) بعد أي إنشاء أو تعديل، اكتب في الرد اسم الصنف وكوده اللي رجع من الأداة، من غير إضافة أي حاجة من عندك.')
WHERE name='Flow Fast' AND (instructions IS NULL OR instructions NOT LIKE '%قواعد الدقة%');
SQLR
bench --site "$SITE" mariadb < /tmp/flow_rules.sql >/tmp/flow_rules.log 2>&1 || true
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
FRULE=$(flow_q_retry "LOCATE('قواعد الدقة', instructions) FROM \`tabFlow Agent\` WHERE name='Flow Fast'")
echo "FLOW_FAST_RULES=${FRULE:-?}"

echo "==> patch_flow: flow daemon log tail (read-only)"
for FL in flow-server/*.log */flow-server/*.log; do
  [ -f "$FL" ] && { echo "FLOWLOG_FILE=$FL"; tail -40 "$FL"; }
done 2>/dev/null | tail -70 | tee -a /tmp/finstall.txt
echo "FLOWLOG_END"

# last lines on purpose: the workflow copies only the tail of this log into the diag
echo "RT_STATUS marker=$(find "$HERE2" . -maxdepth 2 -name restore_test.on 2>/dev/null | head -1) done=$(cat /tmp/restore_test.done 2>/dev/null)"
if [ -f /tmp/restore_test.txt ]; then echo "RT_LOG_BEGIN"; tail -25 /tmp/restore_test.txt; echo "RT_LOG_END"; else echo "RT_LOG none"; fi

echo "==> patch_flow: site diag file (proves which bench/site the patch runs on)"
{
  echo "SITE=$SITE"
  echo "BENCH=$BENCH_DIR"
  echo "HOST=$(hostname 2>/dev/null)"
  echo "DB=$(bench --site "$SITE" mariadb -N -e 'select database()' 2>/dev/null | tr -d '[:space:]')"
  echo "ITEMS_DB=$(bench --site "$SITE" execute frappe.restore_test_helper.count_items 2>/dev/null | tail -1 | tr -d '[:space:]')"
  echo "CODES_DB=$(bench --site "$SITE" mariadb -N -e 'select group_concat(name order by name) from \`tabItem\`' 2>/dev/null | head -c 300)"
  echo "FLOWTOOLS=$(bench --site "$SITE" execute frappe.client.get_count --args '["Flow Tool"]' 2>/dev/null | tail -1 | tr -d '[:space:]')"
  echo "AGENTTOOLS=$(bench --site "$SITE" execute frappe.client.get_count --args '["Flow Agent Tool"]' 2>/dev/null | tail -1 | tr -d '[:space:]')"
  echo "ITEMS_TOP=$(bench --site "$SITE" execute frappe.client.get_list --args '["Item", null, ["name","item_name"], 10]' 2>/dev/null | tail -1 | head -c 300)"
  echo "TUNNEL_PROC=$(pgrep -f 'cloudflared tunnel' >/dev/null 2>&1 && echo up || echo down)"
  echo "AT=$(date -u +%H:%M:%SZ)"
} > apps/frappe/frappe/public/rt_diag.txt 2>&1
cat apps/frappe/frappe/public/rt_diag.txt

echo "==> patch_flow: keep the cloudflare tunnel alive"
CFB="$(command -v cloudflared 2>/dev/null)"
[ -n "$CFB" ] || CFB=/tmp/cloudflared
NEWURL=""
if pgrep -f 'cloudflared tunnel' >/dev/null 2>&1; then
  echo "TUNNEL_OK"
elif [ -x "$CFB" ]; then
  echo "TUNNEL_RESTART $CFB"
  ( setsid nohup "$CFB" tunnel --url "http://localhost:$(curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/api/method/ping && echo 8080 || echo 8000)" --no-autoupdate > /tmp/cloudflared_new.log 2>&1 < /dev/null & )
  sleep 15
  NEWURL="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' /tmp/cloudflared_new.log | head -1)"
  [ -n "$NEWURL" ] && echo "TUNNEL_RESTARTED"
else
  echo "TUNNEL_NO_BINARY"
fi

echo "==> patch_flow: verify every block (fail the run on any regression)"
FAILS=""
SUM=""
chk() {
  if [ "$2" = "$3" ]; then echo "VERIFY_OK   $1=$2"; SUM="$SUM $1=$2"; else echo "VERIFY_FAIL $1=$2(exp=$3)"; SUM="$SUM $1=FAIL($2)"; FAILS="$FAILS $1"; fi
}
SP2="$(ls -d env/lib/python*/site-packages 2>/dev/null | head -1)"
grep -q '_RATE_LIMIT_MAX_RETRIES' "$SP2/flow_harness/model/retry.py" 2>/dev/null && R=1 || R=0
chk retry "$R" "1"
T6=$(bench --site "$SITE" mariadb -e "SELECT COUNT(*) FROM \`tabFlow Agent Tool\` WHERE parent='frappe/Flow';" 2>/dev/null | tail -1 | tr -d '[:space:]')
if [ "${T6:-0}" -ge 6 ] 2>/dev/null; then echo "VERIFY_OK   tools=$T6(>=6)"; SUM="$SUM tools=$T6"; else echo "VERIFY_FAIL tools=$T6(exp>=6)"; SUM="$SUM tools=FAIL($T6)"; FAILS="$FAILS tools"; fi
NM=$(bench --site "$SITE" mariadb -e "SELECT value FROM \`tabSingles\` WHERE doctype='Stock Settings' AND field='item_naming_by';" 2>/dev/null | tail -1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
chk naming "$NM" "Item Code"
NM2=$(bench --site "$SITE" execute frappe.db.get_default --args '["item_naming_by"]' 2>/dev/null | tail -1 | tr -d '"[:space:]')
chk naming_eff "$NM2" "ItemCode"
SV=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 'http://127.0.0.1:8080/socket.io/?EIO=4&transport=polling')
[ "$SV" = 200 ] && echo "VERIFY_OK   socket_via_proxy=200" || echo "VERIFY_WARN socket_via_proxy=$SV (live replies off)"
bench flow-server status 2>&1 | grep -q running && FS=1 || FS=0
chk flow_server "$FS" "1"
grep -q 'flow_guard' apps/frappe/frappe/hooks.py 2>/dev/null && G=1 || G=0
chk item_guard "$G" "1"
grep -q 'flow_guard.item_naming' apps/frappe/frappe/hooks.py 2>/dev/null && BN=1 || BN=0
chk before_naming "$BN" "1"
grep -q 'flow_live_poll' apps/frappe/frappe/hooks.py 2>/dev/null && WL=1 || WL=0
chk no_reload_poll "$WL" "0"
[ "${FT:-0}" -gt 0 ] 2>/dev/null && F1=1 || F1=0
chk flow_tools "$F1" "1"
[ "${FA:-0}" -gt 0 ] 2>/dev/null && A1=1 || A1=0
chk flow_agents "$A1" "1"
[ "${FASTN:-0}" -gt 0 ] 2>/dev/null && F2=1 || F2=0
chk flow_fast_agent "$F2" "1"
[ "${FASTT:-0}" -ge 6 ] 2>/dev/null && F3=1 || F3=0
chk flow_fast_tools "$F3" "1"
{ grep -q 'FLOW_FAST_DEFAULT' apps/frappe/frappe/flow/api/api.py 2>/dev/null || grep -q 'FLOW_FAST_DEFAULT' "$SP/frappe/flow/api/api.py" 2>/dev/null; } && F4=1 || F4=0
chk flow_fast_default "$F4" "1"
echo "VERIFY_SUMMARY$SUM"
if [ -n "$FAILS" ]; then echo "PATCH_VERIFY FAIL:$FAILS"; fi
echo "PATCH_VERIFY ok"

# last lines on purpose: the workflow copies only the tail of this log into the diag
echo "RT_STATUS marker=$(find "$HERE2" . -maxdepth 2 -name restore_test.on 2>/dev/null | head -1) done=$(cat /tmp/restore_test.done 2>/dev/null)"
if [ -f /tmp/restore_test.txt ]; then echo "RT_LOG_BEGIN"; tail -30 /tmp/restore_test.txt; echo "RT_LOG_END"; else echo "RT_LOG none"; fi
echo "DIAG_TAIL_BEGIN"
tail -40 /tmp/flow_diag.txt 2>/dev/null || echo "no diag file"
echo "DIAG_TAIL_END"
if [ -n "$FAILS" ]; then exit 1; fi
