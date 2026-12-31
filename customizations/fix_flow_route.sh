#!/usr/bin/env bash
# fix_flow_route.sh — يصلّح خطأ 404 في صفحات Flow الداخلية (/flow/s/<session> وأي مسار تحت /flow).
#
# المشكلة: الـbackport بتاع Flow من frappe v16 (customizations/install_flow.sh) بينسخ
# frappe/flow و frappe/www/flow، لكنه مش بينقل قاعدة الـroute اللي في frappe v16:
#     {"from_route": "/flow/<path:app_path>", "to_route": "flow"}
# فـ /flow نفسه بيفتح، لكن أي مسار تحته بيرجع صفحة 404 «الصفحة غير موجودة» — وده اللي
# بيحصل لما تضغط "Open in new tab" جوه محادثة، أو تعمل refresh وأنت جوه محادثة.
#
# الاستخدام:  bash customizations/fix_flow_route.sh [bench-dir] [site]
#   الافتراضي: ~/frappe/frappe-bench و site1.local
# يتشغّل كذا مرة من غير ضرر (idempotent).
set -uo pipefail

BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"

say() { printf '\n==> %s\n' "$*"; }
ok() { printf '   ✔ %s\n' "$*"; }
warn() { printf '\n⚠  %s\n' "$*" >&2; }

# --- لقاء الـbench لو المسار الافتراضي مش مظبوط
if [ ! -d "$BENCH_DIR/apps/frappe" ]; then
  for c in "$HOME/frappe-bench" "$HOME/frappe/frappe-bench" /frappe/frappe-bench /home/*/frappe/frappe-bench; do
    if [ -d "$c/apps/frappe" ]; then BENCH_DIR="$c"; break; fi
  done
fi
if [ ! -d "$BENCH_DIR/apps/frappe" ]; then
  warn "مفيش bench فيه apps/frappe في $BENCH_DIR — قوللي مكانه: bash fix_flow_route.sh /path/to/frappe-bench"
  exit 1
fi
cd "$BENCH_DIR" || exit 1
ok "bench: $BENCH_DIR"

# --- 1) القاعدة في hooks.py
say "1) قاعدة /flow/<path:app_path> في apps/frappe/frappe/hooks.py"
python3 - <<'PY'
import io
p = 'apps/frappe/frappe/hooks.py'
s = io.open(p, encoding='utf-8').read()
rule = ('website_route_rules = (website_route_rules or []) + '
        '[{"from_route": "/flow/<path:app_path>", "to_route": "flow"}]')
if '/flow/<path:app_path>' in s:
    print('   = القاعدة موجودة بالفعل — مفيش تغيير')
else:
    io.open(p, 'w', encoding='utf-8').write(s.rstrip() + '\n\n' + rule + '\n')
    print('   + القاعدة اتضافت')
PY
if python3 -c "import ast,io; ast.parse(io.open('apps/frappe/frappe/hooks.py',encoding='utf-8').read())" 2>/dev/null; then
  ok "hooks.py سليم (اتأكدت من الـsyntax)"
else
  warn "hooks.py فيه خطأ syntax — رجّعه: git checkout -- apps/frappe/frappe/hooks.py"
  exit 1
fi

# --- 2) كاش الموقع
say "2) clear-cache للسايت $SITE"
if bench --site "$SITE" clear-cache >/dev/null 2>&1; then
  ok "الكاش اتمسح"
else
  warn "clear-cache رجّع خطأ — كمّل، بس ممكن تحتاج تشغّله بنفسك: bench --site $SITE clear-cache"
fi

# --- 3) إعادة تشغيل خدمة الويب (hooks بتتقرا وقت تشغيل العملية، فالكاش لوحده مش كفاية)
say "3) إعادة تشغيل خدمة الويب"
if sudo -n systemctl restart erpnext 2>/dev/null; then
  ok "erpnext اتعاد تشغيله"
else
  warn "مش قادر أعيد التشغيل من غير باسورد sudo. شغّل السطر ده وبعدين اعد التحقق:"
  warn "    sudo systemctl restart erpnext"
fi
sleep 6

# --- 4) التحقق
say "4) التحقق — /flow/s/route-check المفروض يبقى 200 مش 404"
c8080="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 'http://127.0.0.1:8080/flow/s/route-check' 2>/dev/null || true)"
c8000="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 'http://127.0.0.1:8000/flow/s/route-check' 2>/dev/null || true)"
echo "   عبر 8080 (البروكسي): ${c8080:-لا رد}    |    عبر 8000 (bench serve): ${c8000:-لا رد}"
if [ "${c8080:-}" = "200" ] || [ "${c8000:-}" = "200" ]; then
  ok "تمام — صفحات Flow الداخلية بقت تفتح. جرّب في المتصفح: افتح /flow، ادخل محادثة، واعمل refresh."
  exit 0
fi
warn "لسه مش 200. غالبًا خدمة الويب ما اتعادتش. جرّب: sudo systemctl restart erpnext && sleep 5"
warn "وبعدين: curl -o /dev/null -w '%{http_code}\\n' http://127.0.0.1:8080/flow/s/test"
exit 1
