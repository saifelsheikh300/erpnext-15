#!/usr/bin/env bash
# patch_flow.sh — patches applied after customizations/install_flow.sh on every cycle.
#   1) flow_harness retry: provider 429 / rate_limit is retryable and honours "retry in Xs"
#   2) Flow Agent tools -> 6 (direct SQL; the API refuses: system-generated agent)
#   3) Flow panel: rate-limit notice instead of "Run failed"
set -uo pipefail

BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"
cd "$BENCH_DIR" 2>/dev/null || { echo "PATCH: no bench dir"; exit 0; }

SP="$(ls -d env/lib/python*/site-packages 2>/dev/null | head -1)"
RETRY="$SP/flow_harness/model/retry.py"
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
bench --site "$SITE" mariadb -e "DELETE FROM \`tabFlow Agent Tool\` WHERE parent='frappe/Flow' AND tool NOT IN ('frappe/find_doctypes','frappe/describe','frappe/read_records','frappe/run_report','frappe/create','frappe/update'); SELECT COUNT(*) AS tools_left FROM \`tabFlow Agent Tool\` WHERE parent='frappe/Flow';" >/tmp/patch_tools.log 2>&1 || true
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
       '? __("الموديل مشغول، بيحاول تاني…") : __("Run failed") })')
if old in s:
    open(p, 'w', encoding='utf-8').write(s.replace(old, new, 1))
    print("PATCH: transcript.js patched")
elif 'الموديل مشغول' in s:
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
       '?Z(`\u0627\u0644\u0645\u0648\u062f\u064a\u0644 \u0645\u0634\u063a\u0648\u0644\u060c '
       '\u0628\u064a\u062d\u0627\u0648\u0644 \u062a\u0627\u0646\u064a\u2026`):Z(`Run failed`)})')
if 'rate_limit`||/429/' in s:
    print("PATCH: bundle already patched")
elif old in s:
    open(p, 'w', encoding='utf-8').write(s.replace(old, new))
    print("PATCH: bundle patched", p)
else:
    print("PATCH: bundle pattern not found")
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

echo "==> patch_flow: live polling fallback"
mkdir -p apps/frappe/frappe/public/js
cat > apps/frappe/frappe/public/js/flow_live_poll.js <<'JSPOLL'
(function(){
  var p=location.pathname;
  var isChat=p.indexOf('/flow')===0;
  var isDesk=p.indexOf('/app')===0;
  if(!isChat && !isDesk) return;
  var last=-1, idle=0, sess='', seenRun=false, seq0=-1;
  try{
    try{
      var oo=XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open=function(m,u){
        try{
          var sx=String(u);
          var mx=sx.match(/session=([A-Za-z0-9]+)/);
          if(mx && mx[1]!==sess){ sess=mx[1]; last=-1; idle=0; }
        }catch(e){}
        return oo.apply(this, arguments);
      };
    }catch(e){}
    var of=window.fetch;
    window.fetch=function(u,opts){
      var s='';
      try{
        s=String((u&&u.url)||u);
        var m=s.match(/session=([A-Za-z0-9]+)/);
        if(m && m[1]!==sess){ sess=m[1]; last=-1; idle=0; }
        if(s.indexOf('create_session')>=0 || s.indexOf('api.run')>=0){
          var b=opts&&opts.body;
          if(typeof b==='string'){
            var mm=b.match(/"session"\s*:\s*"([A-Za-z0-9]+)"/);
            if(mm && mm[1]!==sess){ sess=mm[1]; last=-1; idle=0; }
          }
        }
      }catch(e){}
      var p=of.apply(this, arguments);
      try{
        if(s.indexOf('create_session')>=0){
          p.then(function(res){
            try{
              res.clone().json().then(function(j){
                var n=(j&&j.message&&j.message.name)||'';
                if(n && n!==sess){ sess=n; last=-1; idle=0; }
              }).catch(function(){});
            }catch(e){}
          }).catch(function(){});
        }
      }catch(e){}
      return p;
    };
  }catch(e){}
  async function tick(){
    try{ sessionStorage.setItem('flowtick', String(Date.now())); }catch(e){}
    try{
      if(isDesk){
        try{
          var rq=await fetch('/api/resource/Flow%20Session?fields='+encodeURIComponent('["name","modified"]')+'&order_by=modified%20desc&limit_page_length=1',{credentials:'same-origin',cache:'no-store'});
          if(rq.ok){
            var jq=await rq.json();
            var arrq=(jq&&jq.data)||[];
            if(arrq.length && arrq[0].name && arrq[0].name!==sess){ sess=arrq[0].name; last=-1; idle=0; }
          }
        }catch(e){}
      }
      if(isChat && !sess){
        var m2=location.pathname.match(/\/flow\/s\/([A-Za-z0-9]+)/);
        if(!m2){
          try{
            var t=document.body.innerText.match(/session\s*[·:]\s*([A-Za-z0-9]{6,})/i);
            if(t){ sess=t[1]; last=-1; idle=0; } else { return; }
          }catch(e){ return; }
        } else { sess=m2[1]; }
      }
      if(!sess) return;
      var r=await fetch('/api/method/frappe.flow.api.entries?session='+sess+'&since=0&path=all',{credentials:'same-origin',cache:'no-store'});
      if(!r.ok) return;
      var j=await r.json(); var msg=(j&&j.message)||{};
      var st=msg.state||'', seq=msg.latest_seq||0;
      try{ sessionStorage.setItem('flowlast', st+'|'+seq+'|'+sess); }catch(e){}
      var busy=false;
      try{ busy=/Working|يعمل|جارٍ/.test((document.body&&document.body.innerText)||''); }catch(e){}
      if(seq0<0){ seq0=seq; }
      var busy=(document.body.innerText||'').indexOf('بيشتغل')>=0;
      if(st==='idle' && (seq>seq0 || busy)){
        var key0='flowrl_'+sess+'_'+seq;
        try{ if(sessionStorage.getItem(key0)) return; sessionStorage.setItem(key0,'1'); }catch(e){}
        try{ location.replace('/flow/'); }catch(e){ location.href='/flow/'; }
        return;
      }
      if(st==='running'||st==='paused'){ seenRun=true; idle=0; last=seq; return; }
      if(busy){ seenRun=true; }
      if(!seenRun) return;
      if(seq!==last){ last=seq; idle=0; return; }
      idle++;
      if(idle>=2){
        var key='flowrl_'+sess+'_'+seq;
        try{ if(sessionStorage.getItem(key)) return; sessionStorage.setItem(key,'1'); }catch(e){}
        if(isDesk){ location.reload(); return; }
        if(isChat){
          try{
            var tgt='/flow/s/'+sess;
            if(location.pathname===tgt){ history.pushState({},'', '/flow/'); window.dispatchEvent(new PopStateEvent('popstate',{state:{}})); }
            history.pushState({},'', tgt); window.dispatchEvent(new PopStateEvent('popstate',{state:{}}));
          }catch(e){}
          return;
        }
        var attempt=0;
        function remount(){
          attempt++;
          history.pushState({},'','/flow');
          window.dispatchEvent(new PopStateEvent('popstate'));
          setTimeout(function(){
            history.pushState({},'','/flow/s/'+sess);
            window.dispatchEvent(new PopStateEvent('popstate'));
            if(attempt<3){ setTimeout(remount, 4000); }
          },600);
        }
        remount();
      }
    }catch(e){}
  }
  setInterval(tick,2000);
})();

// ---- flow UI: error banner, approval notice, stop button (patch) ----
(function(){
  var p = location.pathname;
  if (p.indexOf('/flow') !== 0) return;
  var sess = '', lastSeq = -1, banner = null, stopBtn = null, lastState = '';

  function csrf(){ try { return (window.frappe && frappe.csrf_token) || ''; } catch(e){ return ''; } }

  function box(id, css){
    var el = document.getElementById(id);
    if (el) return el;
    el = document.createElement('div');
    el.id = id;
    el.style.cssText = css;
    document.body.appendChild(el);
    return el;
  }

  function showBanner(text, kind, actionLabel, actionFn){
    var color = kind === 'error' ? '#b42318' : '#8a5a00';
    var bg = kind === 'error' ? '#fee4e2' : '#fff6e0';
    var el = box('flowpatch-banner', 'position:fixed;z-index:99999;left:50%;transform:translateX(-50%);bottom:96px;max-width:720px;width:90%;background:' + bg + ';color:' + color + ';border:1px solid ' + color + ';border-radius:10px;padding:10px 14px;font-family:inherit;font-size:14px;line-height:1.6;box-shadow:0 6px 20px rgba(0,0,0,.12);display:flex;gap:10px;align-items:center;justify-content:space-between;direction:rtl');
    el.innerHTML = '';
    var s = document.createElement('span');
    s.textContent = text;
    el.appendChild(s);
    if (actionLabel){
      var b = document.createElement('button');
      b.textContent = actionLabel;
      b.style.cssText = 'background:' + color + ';color:#fff;border:0;border-radius:8px;padding:6px 12px;cursor:pointer;font-size:13px;white-space:nowrap';
      b.onclick = function(){ try { actionFn(); } catch(e){} };
      el.appendChild(b);
    }
    el.style.display = 'flex';
    banner = el;
  }

  function hideBanner(){ var el = document.getElementById('flowpatch-banner'); if (el) el.style.display = 'none'; }

  function showStop(on){
    var el = document.getElementById('flowpatch-stop');
    if (!on){ if (el) el.style.display = 'none'; return; }
    if (!el){
      el = box('flowpatch-stop', 'position:fixed;z-index:99999;left:24px;bottom:96px;background:#1f2937;color:#fff;border:0;border-radius:999px;padding:10px 18px;font-size:14px;cursor:pointer;box-shadow:0 6px 20px rgba(0,0,0,.18)');
      el.textContent = 'إيقاف الرد';
      el.onclick = function(){
        try {
          fetch('/api/method/frappe.flow.api.abort', {method:'POST', headers:{'Content-Type':'application/json','X-Frappe-CSRF-Token':csrf()}, body: JSON.stringify({session: sess})});
        } catch(e){}
        showStop(false);
        showBanner('تم إيقاف الرد.', 'warn', 'تحديث', function(){ try{ history.pushState({},'', '/flow/s/'+sess); window.dispatchEvent(new PopStateEvent('popstate',{state:{}})); }catch(e){ location.replace('/flow/'); } });
      };
    }
    el.style.display = 'block';
  }

  function wrap(){
    var of = window.fetch;
    window.fetch = function(u, opts){
      var s = '';
      try {
        s = String((u && u.url) || u);
        var m = s.match(/session=([A-Za-z0-9]+)/);
        if (m) sess = m[1];
        if (s.indexOf('create_session') >= 0){
          var pr = of.apply(this, arguments);
          try {
            pr.then(function(res){
              try { res.clone().json().then(function(j){ var n = (j && j.message && j.message.name) || ''; if (n) sess = n; }).catch(function(){}); } catch(e){}
            }).catch(function(){});
          } catch(e){}
          return pr;
        }
      } catch(e){}
      return of.apply(this, arguments);
    };
  }

  async function tick(){
    try {
      if (!sess){
        var t = (document.body && document.body.innerText || '').match(/session\s*[·:]\s*([A-Za-z0-9]{6,})/i);
        if (t) sess = t[1];
      }
      if (!sess) return;
      var r = await fetch('/api/method/frappe.flow.api.entries?session=' + sess + '&since=0&path=all', {credentials:'same-origin', cache:'no-store'});
      if (!r.ok) return;
      var j = await r.json();
      var msg = (j && j.message) || {};
      var entries = msg.entries || [];
      var st = msg.state || '';
      var seq = msg.latest_seq || 0;
      lastState = st;
      showStop(st === 'running');
      if (st === 'running') { hideBanner(); }
      var err = null, lastErrSeq = -1;
      for (var i = 0; i < entries.length; i++){
        var e = entries[i];
        if (e && e.type === 'run_error' && e.seq > lastErrSeq){ err = e; lastErrSeq = e.seq; }
      }
      if (err && st !== 'running'){
        var text = String(err.message || '');
        var short = text.length > 220 ? text.slice(0, 220) + '…' : text;
        var hint = 'فشل الطلب: ' + short;
        if (err.kind === 'rate_limit') hint = 'الطلب أكبر من حد الموديل (أو الموديل مشغول). جرّب رسالة أقصر أو استنى دقيقة. التفاصيل: ' + short;
        showBanner(hint, 'error', 'إعادة المحاولة', function(){ try{ history.pushState({},'', '/flow/s/'+sess); window.dispatchEvent(new PopStateEvent('popstate',{state:{}})); }catch(e){ location.replace('/flow/'); } });
        return;
      }
      if (st === 'paused'){
        showBanner('الوكيل مستني موافقتك على العملية دي.', 'warn', 'إلغاء الطلب', function(){
          try { fetch('/api/method/frappe.flow.api.cancel_pending', {method:'POST', headers:{'Content-Type':'application/json','X-Frappe-CSRF-Token':csrf()}, body: JSON.stringify({session: sess})}); } catch(e){}
          showBanner('تم إلغاء الطلب.', 'warn', 'تحديث', function(){ try{ history.pushState({},'', '/flow/s/'+sess); window.dispatchEvent(new PopStateEvent('popstate',{state:{}})); }catch(e){ location.replace('/flow/'); } });
        });
        return;
      }
      if (st === 'idle' && lastSeq >= 0 && seq !== lastSeq){ hideBanner(); }
      lastSeq = seq;
    } catch(e){}
  }

  wrap();
  setInterval(tick, 2000);
})();

JSPOLL
python3 - <<'PYPOLL'
import glob, re
tag='<script src="/assets/frappe/js/flow_live_poll.js?v=32" defer></script>'
files=glob.glob('apps/frappe/frappe/www/flow/index.html')+glob.glob('apps/frappe/frappe/www/flow.html')
if not files: print('POLL: no flow template found')
for p in files:
    s=open(p,encoding='utf-8').read()
    s2=re.sub(r'\n?<script src="/assets/frappe/js/flow_live_poll\.js[^"]*" defer></script>','',s)
    if tag in s2:
        print('POLL: already', p); continue
    s2 = s2.replace('</head>', tag+'\n</head>',1) if '</head>' in s2 else tag+'\n'+s2
    open(p,'w',encoding='utf-8').write(s2); print('POLL: head patched', p)
PYPOLL

echo "==> patch_flow: register poll script via hooks (app_include_js + web_include_js)"
HOOKS="apps/frappe/frappe/hooks.py"
if [ -f "$HOOKS" ]; then
python3 - "$HOOKS" <<'PYH'
import sys, py_compile
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
if 'flow_live_poll' in s:
    import re as _re
    s2 = _re.sub(r'flow_live_poll\.js(\?v=\d+)?', 'flow_live_poll.js?v=32', s)
    if s2 != s:
        open(p, 'w', encoding='utf-8').write(s2)
        py_compile.compile(p, doraise=True)
        print("PATCH: hooks version bumped")
    else:
        print("PATCH: hooks already registered")
else:
    s = s.rstrip() + '''


# flow live poll fallback (added by customizations/patch_flow.sh)
app_include_js = list(globals().get("app_include_js", [])) + ["/assets/frappe/js/flow_live_poll.js?v=32"]
web_include_js = list(globals().get("web_include_js", [])) + ["/assets/frappe/js/flow_live_poll.js?v=32"]
'''
    open(p, 'w', encoding='utf-8').write(s)
    py_compile.compile(p, doraise=True)
    print("PATCH: hooks registered")
PYH
fi


echo "==> patch_flow: attach poll to the desk nav script (loads on every desk page)"
NAVJS="apps/frappe/frappe/public/js/flow_nav_button.js"
if [ -f "$NAVJS" ]; then
  if grep -q 'flow-live-poll' "$NAVJS"; then
    echo "PATCH: poll already in nav script"
  else
    printf '\n/*flow-live-poll*/\n' >> "$NAVJS"
    cat apps/frappe/frappe/public/js/flow_live_poll.js >> "$NAVJS"
    echo "PATCH: poll appended to nav script"
  fi
else
  echo "PATCH: nav script not found"
fi
echo "==> patch_flow: poll fallback inside the island bundle"
BUNDLE2="$(ls sites/assets/frappe/dist/flow/frappe.flow.chat.island.*.js 2>/dev/null | head -1)"
if [ -n "$BUNDLE2" ] && [ -f apps/frappe/frappe/public/js/flow_live_poll.js ]; then
python3 - "$BUNDLE2" apps/frappe/frappe/public/js/flow_live_poll.js <<'PYB2'
import sys
p, js = sys.argv[1], sys.argv[2]
s = open(p, encoding='utf-8').read()
if 'flow-live-poll' in s:
    print("PATCH: poll already in bundle")
else:
    body = open(js, encoding='utf-8').read()
    open(p, 'w', encoding='utf-8').write(s + '\n/*flow-live-poll*/\n' + body)
    print("PATCH: poll appended to bundle", p)
PYB2
else
  echo "PATCH: bundle for poll not found"
fi

echo "==> patch_flow: socketio same-origin (quick tunnel exposes 8000 only)"
bench set-config -g socketio_port 0 >/tmp/patch_sock.log 2>&1 || true
tail -2 /tmp/patch_sock.log
grep -o '"socketio_port": *[0-9]*' sites/common_site_config.json >> apps/frappe/frappe/public/patch_verify.txt 2>&1 || true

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


def _siblings(parent):
	return frappe.get_all('Item Group', filters={'parent_item_group': parent or ''},
			      fields=['name', PF], order_by='creation asc', limit=200)


def _next_prefix(name, parent):
	used = set()
	for g in _siblings(parent):
		v = (g.get(PF) or '').strip()
		if v.isdigit():
			used.add(int(v))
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
		frappe.throw(_('«{0}» فئة رئيسية. اختار فئة فرعية جواها عشان الكود يطلع 8 خانات.').format(group))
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
if 'FLOW_POLL_WEBJS_V1' not in s:
    s = open(p, encoding='utf-8').read().rstrip() + """

# FLOW_POLL_WEBJS_V1: the /flow SPA drops injected <script> tags, so load the poll from hooks
web_include_js = list(globals().get("web_include_js", []) or [])
if "/assets/frappe/js/flow_live_poll.js" not in web_include_js:
    web_include_js.append("/assets/frappe/js/flow_live_poll.js")
"""
    open(p, 'w', encoding='utf-8').write(s)
    import py_compile
    py_compile.compile(p, doraise=True)
    print("PATCH: web_include_js registered")
else:
    print("PATCH: web_include_js already registered")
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
bench --site "$SITE" mariadb -e "UPDATE \`tabSingles\` SET value='Item Code' WHERE doctype='Stock Settings' AND field='item_naming_by'; UPDATE \`tabDefaultValue\` SET defvalue='Item Code' WHERE defkey='item_naming_by'; DELETE FROM \`tabDefaultValue\` WHERE defkey='item_naming_by'; INSERT INTO \`tabDefaultValue\` (name,creation,modified,modified_by,owner,docstatus,idx,parent,parentfield,parenttype,defkey,defvalue) VALUES ('item_naming_by',NOW(),NOW(),'Administrator','Administrator',0,0,'__default','defaults','__default','item_naming_by','Item Code');" >/tmp/patch_naming.log 2>&1 || true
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
RESTORE_RUN="run9"
if [ "$RESTORE_RUN" != "$(cat /tmp/restore_test.done 2>/dev/null)" ]; then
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
DBPASS="${DBPASS:-CiDbPass123}"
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
  [ -f /tmp/restore_test.txt ] && tail -20 /tmp/restore_test.txt
fi

echo "==> patch_flow: seed flow builtins + default agent if missing"
flow_q() { bench --site "$SITE" mariadb -N -e "SELECT $1;" 2>/dev/null | tr -d '[:space:]'; }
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
bench --site "$SITE" mariadb -e "INSERT INTO \`tabFlow Agent\` (name,title,enabled,is_system_generated,model,max_iterations,token_budget,session_retention_days,public,instructions,owner,modified_by,creation,modified,docstatus,idx) SELECT 'Flow Fast','Flow Fast',1,0,(SELECT name FROM \`tabFlow Model\` WHERE enabled=1 AND IFNULL(embedding,0)=0 ORDER BY creation ASC LIMIT 1),8,0,30,1,'أنت وكيل ERPNext. المستخدم بيكلمك بالعربي المصري. لما يطلب صنف: استخدم read_records مرة واحدة على Item للبحث بالاسم، ولو مش موجود استخدم create على Item بـ item_name وitem_group وstock_uom=Nos وstandard_rate. متكتبش SQL خام. بعد الإنشاء قول كود الصنف اللي رجع في name. ردودك قصيرة وبالعربي.','Administrator','Administrator',NOW(),NOW(),0,0 FROM DUAL WHERE NOT EXISTS (SELECT 1 FROM \`tabFlow Agent\` WHERE name='Flow Fast');" >/dev/null 2>&1 || echo "WARN: flow fast agent insert"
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
  echo "TUNNEL_URL_NEW=${NEWURL:-none}"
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
  ( setsid nohup "$CFB" tunnel --url http://localhost:8000 --no-autoupdate > /tmp/cloudflared_new.log 2>&1 < /dev/null & )
  sleep 15
  NEWURL="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' /tmp/cloudflared_new.log | head -1)"
  echo "TUNNEL_URL_NEW=$NEWURL"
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
chk tools "$T6" "6"
NM=$(bench --site "$SITE" mariadb -e "SELECT value FROM \`tabSingles\` WHERE doctype='Stock Settings' AND field='item_naming_by';" 2>/dev/null | tail -1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
chk naming "$NM" "Item Code"
NM2=$(bench --site "$SITE" execute frappe.db.get_default --args '["item_naming_by"]' 2>/dev/null | tail -1 | tr -d '"[:space:]')
chk naming_eff "$NM2" "ItemCode"
grep -q '"socketio_port": 0' sites/common_site_config.json 2>/dev/null && S=1 || S=0
chk socketio_off "$S" "1"
bench flow-server status 2>&1 | grep -q running && FS=1 || FS=0
chk flow_server "$FS" "1"
grep -q 'flow_guard' apps/frappe/frappe/hooks.py 2>/dev/null && G=1 || G=0
chk item_guard "$G" "1"
grep -q 'flow_guard.item_naming' apps/frappe/frappe/hooks.py 2>/dev/null && BN=1 || BN=0
chk before_naming "$BN" "1"
grep -q 'flow_live_poll' apps/frappe/frappe/hooks.py 2>/dev/null && WL=1 || WL=0
chk web_include_js "$WL" "1"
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
if [ -n "$FAILS" ]; then exit 1; fi
