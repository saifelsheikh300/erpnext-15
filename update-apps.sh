#!/usr/bin/env bash
# update-apps.sh — تحديث تطبيقات الريبو على تسطيب شغال، من غير إعادة تسطيب ومن غير لمس البيانات.
# الخطوات: نسخة احتياطية → تحديث الكود من الفرع → migrate → build → clear-cache →
#          خدمتين دائميتين (socketio للتحديث المباشر + flow-server للـAI) → فحص → رجوع تلقائي لو فشل.
set -uo pipefail

BENCH_DIR="${BENCH_DIR:-$HOME/frappe/frappe-bench}"
SITE="${SITE:-site1.local}"
REPO="${REPO:-saifelsheikh300/erpnext-15}"
BRANCH="${BRANCH:-flow-realtime-v2}"
# صيغة كل عنصر: <اسم المجلد في الريبو>:<اسم التطبيق في bench>
# restore-app مجلده فيه شرطة لكن اسم التطبيق restore_app — لو اتحط بالشرطة،
# bench بيتعامل معاه كـmodule اسمه restore-app ويفشل بـModuleNotFoundError.
APPS="eo_bridge:eo_bridge restore-app:restore_app eo_theme:eo_theme"
SOCKET_UNIT="/etc/systemd/system/erpnext-socketio.service"
FLOW_UNIT="/etc/systemd/system/erpnext-flow-server.service"

say()  { printf '\n==> %s\n' "$*"; }
ok()   { printf '  \u2714 %s\n' "$*"; }
warn() { printf '  \u26a0 %s\n' "$*"; }
bad()  { printf '  \u2716 %s\n' "$*"; }

[ -d "$BENCH_DIR" ] || { bad "مجلد bench مش موجود: $BENCH_DIR — شغّل المثبت الأول."; exit 1; }
cd "$BENCH_DIR" || exit 1
export PATH="$HOME/.local/bin:$BENCH_DIR/env/bin:$PATH"
BENCH_PATH="$HOME/.local/bin:$BENCH_DIR/env/bin:/usr/local/bin:/usr/bin:/bin"

say "1) نسخة احتياطية إجبارية قبل أي حاجة"
BK_LOG=/tmp/update-apps-backup.log
BK_DIR="$BENCH_DIR/sites/$SITE/private/backups"
if bench --site "$SITE" backup --with-files > "$BK_LOG" 2>&1; then
  ok "النسخة اتعملت في $BK_DIR"
  ls -1t "$BK_DIR" 2>/dev/null | head -3 | sed 's/^/    /'
else
  tail -20 "$BK_LOG"
  bad "النسخة الاحتياطية فشلت — مش هكمل."
  exit 1
fi

restore_latest() {
  local db pub priv
  db=$(ls -1t "$BK_DIR"/*-database.sql.gz 2>/dev/null | head -1)
  pub=$(ls -1t "$BK_DIR"/*-files.tar 2>/dev/null | head -1)
  priv=$(ls -1t "$BK_DIR"/*-private-files.tar 2>/dev/null | head -1)
  [ -n "${db:-}" ] || { bad "مفيش ملف نسخة للاسترجاع."; return 1; }
  say "رجوع للنسخة الاحتياطية"
  local args=(--force)
  [ -n "${pub:-}" ] && args+=(--with-public-files "$pub")
  [ -n "${priv:-}" ] && args+=(--with-private-files "$priv")
  if bench --site "$SITE" restore "$db" "${args[@]}" >/tmp/update-apps-restore.log 2>&1; then
    bench --site "$SITE" migrate >/dev/null 2>&1 || true
    bench --site "$SITE" clear-cache >/dev/null 2>&1 || true
    ok "السايت رجع للنسخة الاحتياطية"
    return 0
  fi
  tail -20 /tmp/update-apps-restore.log
  bad "الاسترجاع نفسه فشل — النسخة موجودة في $BK_DIR"
  return 1
}

say "2) تحديث كود التطبيقات من فرع $BRANCH"
TMP="$(mktemp -d)"
ZIP="$TMP/repo.zip"
URL="https://codeload.github.com/$REPO/zip/refs/heads/$BRANCH"
if curl -fsSL --retry 3 --max-time 600 -o "$ZIP" "$URL"; then
  if python3 -m zipfile -e "$ZIP" "$TMP/src" >/dev/null 2>&1; then
    ROOT="$(find "$TMP/src" -maxdepth 1 -mindepth 1 -type d | head -1)"
    if [ -n "${ROOT:-}" ]; then
      for pair in $APPS; do
        srcname="${pair%%:*}"
        app="${pair##*:}"
        src="$ROOT/$srcname"
        if [ ! -d "$src" ]; then warn "$srcname مش موجود في الفرع — هسيبه زي ما هو"; continue; fi
        if [ -d "apps/$app" ]; then
          rm -rf "apps/$app.new"
          cp -r "$src" "apps/$app.new"
          rm -rf "apps/$app.old"
          mv "apps/$app" "apps/$app.old"
          mv "apps/$app.new" "apps/$app"
          rm -rf "apps/$app.old"
          ok "$app اتحدّث من الفرع"
        else
          cp -r "$src" "apps/$app"
          ok "$app اتحط في apps/ (كان مش موجود)"
        fi
        # لو فيه مجلد قديم بالاسم الغلط (restore-app) بنشيله عشان ميتعارضش
        if [ "$app" != "$srcname" ] && [ -d "apps/$srcname" ]; then
          rm -rf "apps/$srcname"
          warn "اتشال مجلد قديم بالاسم الغلط: apps/$srcname"
        fi
      done
    else
      warn "فك الضغط طلع فاضي — هنكمّل بالكود الحالي"
    fi
  else
    warn "فك ZIP فشل — هنكمّل بالكود الحالي"
  fi
else
  warn "تنزيل الفرع فشل (شوف النت) — هنكمّل بالكود الحالي"
fi
rm -rf "$TMP"

# تنظيف apps.txt من أي اسم غلط بشرطة (restore-app) — bench بيحاول يستورده كـmodule ويفشل
if [ -f sites/apps.txt ] && grep -qxF "restore-app" sites/apps.txt 2>/dev/null; then
  grep -vxF "restore-app" sites/apps.txt > /tmp/apps.txt.clean && mv /tmp/apps.txt.clean sites/apps.txt
  warn "اتشال السطر الغلط restore-app من sites/apps.txt"
fi

# لو المجلد نفسه بالاسم الغلط (بشرطة) بننقله للاسم الصح قبل أي حاجة
if [ -d apps/restore-app ] && [ ! -d apps/restore_app ]; then
  mv apps/restore-app apps/restore_app && warn "اتنقل مجلد apps/restore-app لـapps/restore_app"
fi

# تطبيع sites/apps.txt: أي اسم فيه شرطة أو مجلد مش موجود بيوقّع bench كله بـModuleNotFoundError
if [ -f sites/apps.txt ]; then
  _clean=/tmp/apps.txt.norm
  : > "$_clean"
  while IFS= read -r _l || [ -n "$_l" ]; do
    _l="$(printf '%s' "$_l" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -n "$_l" ] || continue
    _mapped="$_l"
    case "$_l" in restore-app) _mapped="restore_app" ;; esac
    case "$_mapped" in *-*) warn "اتخطّى اسم تطبيق فيه شرطة: $_l"; continue ;; esac
    [ -d "apps/$_mapped" ] || { warn "اتخطّى اسم مش موجود في apps/: $_l"; continue; }
    grep -qxF "$_mapped" "$_clean" 2>/dev/null || printf '%s\n' "$_mapped" >> "$_clean"
  done < sites/apps.txt
  for _d in apps/*/; do
    [ -d "$_d" ] || continue
    _n="$(basename "$_d")"
    case "$_n" in __pycache__|.*) continue ;; esac
    case "$_n" in *-*) continue ;; esac
    [ -f "apps/$_n/$_n/hooks.py" ] || continue
    grep -qxF "$_n" "$_clean" 2>/dev/null || printf '%s\n' "$_n" >> "$_clean"
  done
  if ! cmp -s sites/apps.txt "$_clean"; then
    cp sites/apps.txt "/tmp/apps.txt.bak.$$" 2>/dev/null || true
    mv "$_clean" sites/apps.txt
    warn "اتصلّح sites/apps.txt (نسخة احتياطية في /tmp/apps.txt.bak.$$)"
  else
    rm -f "$_clean"
  fi
  ok "apps.txt: $(tr '\n' ' ' < sites/apps.txt)"
fi
for pair in $APPS; do
  app="${pair##*:}"
  if [ -d "apps/$app" ] && ! grep -qxF "$app" sites/apps.txt 2>/dev/null; then
    echo "$app" >> sites/apps.txt
  fi
done
# التطبيقات لازم تتركب في env (editable) قبل install-app، وإلا bench مبيشوفش الـmodule
for pair in $APPS; do
  app="${pair##*:}"
  [ -d "apps/$app" ] || continue
  if [ -f "apps/$app/pyproject.toml" ] || [ -f "apps/$app/setup.py" ]; then
    if uv pip install -e "apps/$app" --python env/bin/python > /tmp/update-apps-pip-$app.log 2>&1; then
      ok "$app اتركب في env (editable)"
    else
      warn "pip install -e $app فشل (/tmp/update-apps-pip-$app.log)"
      tail -8 "/tmp/update-apps-pip-$app.log" | sed 's/^/    /'
    fi
  fi
done

# أي تطبيق في apps/ مش متسطب على السايت لازم install-app
INSTALLED_APPS="$(bench --site "$SITE" list-apps 2>/dev/null | awk '{print $1}')"
for pair in $APPS; do
  app="${pair##*:}"
  [ -d "apps/$app" ] || continue
  if printf '%s\n' "$INSTALLED_APPS" | grep -qx "$app"; then
    ok "$app متسطب على السايت"
  else
    if bench --site "$SITE" install-app "$app" > /tmp/update-apps-install-$app.log 2>&1; then
      ok "$app اتسطب على السايت"
    else
      warn "install-app $app فشل (/tmp/update-apps-install-$app.log)"
      tail -10 "/tmp/update-apps-install-$app.log" | sed 's/^/    /'
    fi
  fi
done

say "2-ج) متطلبات الـbuild (node + yarn + node_modules)"
# من غير الخطوة دي أي جهاز جديد بيفشل في الـbuild بـ127 (command not found)،
# لأن yarn build بينده esbuild اللي جوه node_modules مش في PATH.
if command -v node >/dev/null 2>&1; then ok "node $(node -v 2>/dev/null)"; else warn "node مش في PATH — الـbuild هيفشل"; fi
if command -v yarn >/dev/null 2>&1; then ok "yarn $(yarn -v 2>/dev/null)"; else warn "yarn مش في PATH — الـbuild هيفشل"; fi
# bench setup requirements بيفشل بـInvalidGitRepositoryError على أي تطبيق مش git repo
# (restore_app بيتنسخ من الريبو، مش بيتكلون). بنمرّر التطبيقات اللي عندها git بس،
# وبنقول بأي تطبيق اتخطى — من غير ما نكسر باقي الخطوات.
_req_apps=()
_skip_apps=()
for _d in apps/*/; do
  [ -d "$_d" ] || continue
  _a="$(basename "$_d")"
  if git -C "$_d" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _req_apps+=("$_a")
  else
    _skip_apps+=("$_a")
  fi
done
[ ${#_skip_apps[@]} -gt 0 ] && warn "تخطّي في setup requirements (مش git repo): ${_skip_apps[*]}"
if [ ${#_req_apps[@]} -gt 0 ]; then
  if bench setup requirements "${_req_apps[@]}" > /tmp/update-apps-requirements.log 2>&1; then
    ok "bench setup requirements خلص (${#_req_apps[@]} تطبيق)"
  else
    warn "setup requirements فشل باللستة (/tmp/update-apps-requirements.log) — بجرب من غير لستة"
    tail -6 /tmp/update-apps-requirements.log | sed 's/^/    /'
    bench setup requirements > /tmp/update-apps-requirements2.log 2>&1 \
      && ok "bench setup requirements (كامل) خلص" \
      || { warn "setup requirements لسه بيفشل — بنكمّل (التركيب اليدوي تحت بيكفي)"; tail -6 /tmp/update-apps-requirements2.log | sed 's/^/    /'; }
  fi
fi
# أي package.json تحت apps/ (جذر التطبيق أو أي مجلد جواه زي frontend/ وroster/).
# مش أسماء مجلدات بالظبط، عشان أي تطبيق جديد أو مجلد فرونت جديد يتغطى لوحده.
#
# سبب إننا مش بنكتفي بـ"node_modules مش موجودة": hrms عنده postinstall بيثبّت
# frontend/ وroster/، ولو node_modules القديمة موجودة الخطوة بتتخطى → postinstall
# مبيشتغلش → roster يفضل من غير vite → bench build بيفشل بـ
# "Cannot find package 'vite' imported from apps/hrms/roster/vite.config.js".
# فالقاعدة: جذر فيه yarn.lock → yarn install كل مرة (سريع لو مفيش تغيير،
# و--frozen-lockfile لو فيه yarn.lock). مجلد فرعي من غير yarn.lock →
# بنثبّته لو node_modules أو .bin ناقص.
_installed=0
_yarn_install_dir() {
  _d="$1"
  _tag="$(printf '%s' "$_d" | tr '/' '-')"
  _args="--network-timeout 600000 --non-interactive"
  if [ -f "$_d/yarn.lock" ]; then
    if ( cd "$_d" && yarn install --frozen-lockfile $_args > "/tmp/update-apps-yarn-$_tag.log" 2>&1 ); then
      ok "yarn install تمام: $_d"; _installed=$((_installed + 1)); return 0
    fi
    warn "frozen-lockfile فشل في $_d — بعيد بـyarn install عادي"
    if ( cd "$_d" && yarn install $_args >> "/tmp/update-apps-yarn-$_tag.log" 2>&1 ); then
      ok "yarn install تمام (بدون lockfile صارم): $_d"; _installed=$((_installed + 1)); return 0
    fi
  else
    if ( cd "$_d" && yarn install $_args > "/tmp/update-apps-yarn-$_tag.log" 2>&1 ); then
      ok "yarn install تمام: $_d"; _installed=$((_installed + 1)); return 0
    fi
  fi
  warn "yarn install فشل: $_d (/tmp/update-apps-yarn-$_tag.log)"
  tail -8 "/tmp/update-apps-yarn-$_tag.log" 2>/dev/null | sed 's/^/    /'
  return 1
}
while IFS= read -r _pkg; do
  [ -f "$_pkg" ] || continue
  _dir="$(dirname "$_pkg")"
  case "$_dir" in */node_modules/*) continue ;; esac
  if [ -f "$_dir/yarn.lock" ]; then
    _yarn_install_dir "$_dir" || true
  elif [ ! -d "$_dir/node_modules" ] || [ -z "$(ls -A "$_dir/node_modules/.bin" 2>/dev/null)" ]; then
    warn "مجلد فرعي محتاج تركيب: $_dir"
    _yarn_install_dir "$_dir" || true
  fi
done < <(find apps -maxdepth 4 -name package.json -not -path '*/node_modules/*' 2>/dev/null | sort)
ok "yarn install اتعمل/اتأكد في $_installed مجلد"

# node_modules/.bin فيه symlink مكسور = تثبيت ناقص بسبب الشبكة → vite/esbuild بيطلعوا
# «not found» رغم إن المجلد موجود. بنفحص اللينكات ونعيد التثبيت لو لقينا واحد مكسور.
for _bin in apps/*/node_modules/.bin apps/*/frontend/node_modules/.bin; do
  [ -d "$_bin" ] || continue
  _pkg_dir="$(dirname "$_bin")"
  for _l in "$_bin"/*; do
    [ -L "$_l" ] || continue
    if [ ! -e "$_l" ]; then
      warn "symlink مكسور: $_l — بعيد yarn install --force في $_pkg_dir"
      ( cd "$_pkg_dir" && yarn install --force --network-timeout 600000 > /tmp/update-apps-yarnfix.log 2>&1 ) \
        && ok "اتصلّح: $_pkg_dir" \
        || { warn "فشل إصلاح $_pkg_dir (/tmp/update-apps-yarnfix.log)"; tail -5 /tmp/update-apps-yarnfix.log | sed 's/^/    /'; }
      break
    fi
  done
done

# frappe بينفّذ `yarn build` جوه كل تطبيق (esbuild.js:run_build_command_for_apps).
# لو .bin مش في PATH، الأدوات (vite/esbuild) بتطلع «not found» — فبنحطها كلها.
for _bin in apps/*/node_modules/.bin apps/*/frontend/node_modules/.bin; do
  [ -d "$_bin" ] && PATH="$PWD/$_bin:$PATH"
done
export PATH
ok "PATH للـbuild فيه $(printf '%s' "$PATH" | tr ':' '\n' | grep -c 'node_modules/.bin') مجلد .bin"

say "3) migrate + build + clear-cache"
if ! bench --site "$SITE" migrate > /tmp/update-apps-migrate.log 2>&1; then
  tail -30 /tmp/update-apps-migrate.log
  bad "migrate فشل."
  restore_latest || true
  exit 1
fi
ok "migrate خلص"
# بعد migrate لازم نعيد ظبط قسم «إيزي أوردرز»: frappe بيعيد مزامنة الـworkspaces
# جوه الـmigrate، و«التكاملات» كانت بترجع parent_page="Tools" فتبان جوه الأدوات.
bench --site "$SITE" execute eo_bridge.setup.run > /tmp/update-apps-eo.log 2>&1 \
  && { ok "قسم إيزي أوردرز اتظبط"; tail -2 /tmp/update-apps-eo.log | sed 's/^/    /'; } \
  || { warn "eo_bridge.setup.run فشل (/tmp/update-apps-eo.log)"; tail -5 /tmp/update-apps-eo.log | sed 's/^/    /'; }
BUILD_FAILED=0
if bench build > /tmp/update-apps-build.log 2>&1; then
  ok "build خلص"
else
  warn "build فشل — بجرب مرة تانية"
  if bench build > /tmp/update-apps-build.log 2>&1; then
    ok "build خلص في المحاولة التانية"
  else
    BUILD_FAILED=1
    warn "build فشل تاني — الـassets ممكن تفضل قديمة والواجهة تطلع ناقصة"
    grep -nE "✖|rror|Cannot|failed|ENOENT|Could not|Killed|out of memory|returned non-zero|exit code 127" /tmp/update-apps-build.log | tail -12 | sed 's/^/    /'
    if grep -q "exit code 127" /tmp/update-apps-build.log 2>/dev/null; then
      echo "    127 = أداة مش موجودة (غالبًا esbuild/node/yarn): جرّب cd $BENCH_DIR && bench setup requirements"
    fi
  fi
fi
# الـdesk في وضع الإنتاج بيكلم /socket.io/ على نفس الأصل، وإحنا مفيش عندنا proxy،
# فالرد المباشر مش بيوصل. dev_server=1 بيخلي العميل يتصل بـ<host>:9000 مباشرة.
# ده مقبول على سايت localhost. ممنوع على سايت مكشوف على النت (بيفتح tracebacks).
bench --site "$SITE" set-config dev_server 1 >/dev/null 2>&1 \
  && ok "dev_server=1 (الـrealtime بيوصل على 9000)" \
  || warn "مقدرتش أضبط dev_server — الرد المباشر ممكن يفضل مش شغال"
bench --site "$SITE" clear-cache >/dev/null 2>&1 && ok "الكاش اتصفّر" || warn "clear-cache رجّع تحذير"

say "3-ب) التعريب: ترجمة الواجهة كاملة"
# frappe v15 بيقرأ الترجمات من ملفات .mo (مش .po). من غير compile-po-to-mo
# الشاشات بتفضل إنجليزي حتى لو لغة السايت عربي.
if bench compile-po-to-mo --locale ar > /tmp/update-apps-i18n.log 2>&1; then
  ok "ملفات الترجمة العربية اتبنت (compile-po-to-mo --locale ar)"
else
  warn "compile-po-to-mo رجّع خطأ (/tmp/update-apps-i18n.log)"
  tail -5 /tmp/update-apps-i18n.log
fi
_AR_MO=$(find sites/assets/locale -path "*/ar/*" -name "*.mo" 2>/dev/null | wc -l)
ok "ملفات ar.mo: $_AR_MO"
bench --site "$SITE" set-config lang ar >/dev/null 2>&1 \
  && ok "لغة السايت = ar" \
  || warn "مقدرتش أضبط لغة السايت"
bench --site "$SITE" execute frappe.db.set_single_value --args '["System Settings","language","ar"]' >/dev/null 2>&1 \
  && ok "System Settings.language = ar" \
  || warn "مقدرتش أضبط System Settings.language"
# أي مستخدم لغته فاضية أو إنجليزي يتحول عربي — ده اللي بيخلي الشاشات عربي له
_ar_ok=0
bench --site "$SITE" mariadb -e "set sql_safe_updates=0; update tabUser set language='ar' where ifnull(language,'') in ('','en','en-US','en_US','en-GB')" >/tmp/update-apps-lang.log 2>&1 \
  && _ar_ok=1
if [ "$_ar_ok" = "0" ]; then
  warn "تحديث اللغة دفعة واحدة فشل — بجرب مستخدم واحد واحد"
  tail -3 /tmp/update-apps-lang.log | sed 's/^/  /'
  for _u in $(bench --site "$SITE" mariadb -N -e "select name from tabUser where ifnull(language,'') in ('','en','en-US','en_US','en-GB')" 2>/dev/null); do
    bench --site "$SITE" execute frappe.db.set_value --args "[\"User\", \"$_u\", \"language\", \"ar\"]" >/dev/null 2>&1 && _ar_ok=$((_ar_ok + 1))
  done
fi
_AR_LANG=$(bench --site "$SITE" mariadb -N -e "select count(*) from tabUser where language='ar'" 2>/dev/null | tr -d '[:space:]')
if [ -n "$_AR_LANG" ] && [ "$_AR_LANG" != "0" ]; then
  ok "المستخدمين لغتهم ar: $_AR_LANG"
else
  warn "مقدرتش أحدّث لغة المستخدمين (شوف /tmp/update-apps-lang.log)"
fi
bench --site "$SITE" clear-cache >/dev/null 2>&1 || true

say "4) خدمتين دائميتين: التحديث المباشر (socketio) و AI (flow-server)"
write_unit() { # $1=file $2=description $3=script-path $4=RestartSec
  sudo tee "$1" >/dev/null <<UNIT
[Unit]
Description=$2
After=network.target mariadb.service erpnext-redis.service
Wants=erpnext-redis.service

[Service]
Type=simple
User=$USER
Environment=HOME=$HOME
WorkingDirectory=$BENCH_DIR
ExecStart=/bin/bash $3
Restart=always
RestartSec=$4

[Install]
WantedBy=multi-user.target
UNIT
}

if command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null || true)" = "systemd" ]; then
  mkdir -p "$BENCH_DIR/scripts" "$BENCH_DIR/logs"
  SOCK_SCRIPT="$BENCH_DIR/scripts/socketio-service.sh"
  FLOW_SCRIPT="$BENCH_DIR/scripts/flow-server-service.sh"

  cat > "$SOCK_SCRIPT" <<SOCK
#!/bin/bash
export PATH="$BENCH_PATH"
cd "$BENCH_DIR/apps/frappe" || exit 1
exec node socketio.js
SOCK

  cat > "$FLOW_SCRIPT" <<FLOW
#!/bin/bash
export PATH="$BENCH_PATH"
cd "$BENCH_DIR" || exit 1
LOG="$BENCH_DIR/logs/flow-server-unit.log"
echo "[unit] start" >> "\$LOG"
bench flow-server start >> "\$LOG" 2>&1 || bench flow-server serve >> "\$LOG" 2>&1 || bench flow-server >> "\$LOG" 2>&1
while true; do
  sleep 30
  if ! bench flow-server status >> "\$LOG" 2>&1; then
    echo "[unit] restart" >> "\$LOG"
    bench flow-server start >> "\$LOG" 2>&1 || bench flow-server serve >> "\$LOG" 2>&1 || bench flow-server >> "\$LOG" 2>&1
  fi
done
FLOW

  chmod +x "$SOCK_SCRIPT" "$FLOW_SCRIPT"

  bench set-config -g socketio_port 9000 >/dev/null 2>&1 && ok "socketio_port=9000 في common_site_config" || warn "مقدرتش أضبط socketio_port"
  write_unit "$SOCKET_UNIT" "ERPNext realtime (socket.io)" "$SOCK_SCRIPT" 5
  write_unit "$FLOW_UNIT" "ERPNext Flow AI server" "$FLOW_SCRIPT" 10

  # فحص الوحدات قبل تفعيلها — أي خطأ في الصياغة بيبان هنا مش في اللوج
  if command -v systemd-analyze >/dev/null 2>&1; then
    for u in "$SOCKET_UNIT" "$FLOW_UNIT"; do
      if systemd-analyze verify "$u" >/tmp/unit-verify.log 2>&1; then ok "الوحدة سليمة: $(basename "$u")"; else warn "الوحدة فيها مشكلة: $(basename "$u")"; tail -5 /tmp/unit-verify.log | sed 's/^/    /'; fi
    done
  fi

  sudo systemctl daemon-reload
  sudo systemctl enable erpnext-socketio erpnext-flow-server >/dev/null 2>&1 || warn "enable رجّع تحذير"
  sudo systemctl restart erpnext-socketio >/dev/null 2>&1 || true
  sudo systemctl restart erpnext-flow-server >/dev/null 2>&1 || true
  sleep 8
  for u in erpnext-socketio erpnext-flow-server; do
    if sudo systemctl is-active --quiet "$u"; then ok "$u شغالة"; else warn "$u مش شغالة: sudo journalctl -u $u -n 30 --no-pager"; fi
  done
  sudo systemctl restart erpnext erpnext-worker erpnext-scheduler >/dev/null 2>&1 || warn "إعادة تشغيل خدمات erpnext رجّعت تحذير"
else
  warn "systemd مش شغال — الخدمتين الدائميتين مش هيتعملوا"
fi

say "5) فحص"
sleep 8
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 http://localhost:8000 2>/dev/null || echo 000)
echo "  HTTP=$code"
bench flow-server status 2>&1 | tail -3 | sed 's/^/  /' || true
if [ "$code" != "200" ] && [ "$code" != "301" ] && [ "$code" != "302" ]; then
  bad "الموقع مش بيرد على 8000 (كود $code)."
  restore_latest || true
  exit 1
fi
ok "الموقع بيرد ($code) — التحديث خلص"

if [ "${BUILD_FAILED:-0}" = "1" ]; then
  echo ""
  bad "BUILD FAILED — التحديث كمّل والموقع بيرد، بس الـassets مش مضمونة."
  echo "  اللوج الكامل: /tmp/update-apps-build.log"
  echo "  السبب الحقيقي (مش التراس): tail -60 /tmp/update-apps-build.log"
  echo "  جرّب تطبيق واحد: cd $BENCH_DIR && bench build --app eo_theme 2>&1 | tail -40"
  echo "  وبعدين: cd $BENCH_DIR && bench build --app frappe 2>&1 | tail -40"
  echo "  بعد ما ينجح: bench --site $SITE clear-cache"
  exit 1
fi
