#!/usr/bin/env bash
# =============================================================================
# restore-on-new-pc.sh — نقل السيستم لجهاز جديد: نسخة كاملة + استرجاع على سايت نضيف
#
# الاستخدام (مفيش أي متغيرات تكتبها بإيدك):
#   bash restore-on-new-pc.sh                 # يدوّر على النسخة في ~/backups
#   bash restore-on-new-pc.sh /path/to/dir    # مجلد فيه الأربعة ملفات
#   bash restore-on-new-pc.sh --verify restored.local    # يطبع أرقام سايت واحد بس
#
# اللي بيعمله بالترتيب:
#   1) بيلاقي أحدث نسخة كاملة (قاعدة + ملفات + private-files + site_config)
#   2) بياخد أرقام السايت القديم (قبل)
#   3) بيعمل سايت جديد نضيف فاضي
#   4) بيرجّع النسخة عليه بالملفات
#   5) بيدمج site_config (مفتاح التشفير) مع سيب قاعدة السايت الجديد
#   6) بيعمل migrate
#   7) بيطبع جدول الأرقام قبل/بعد، وبيرجع بكود فشل لو فيه فرق
#
# ملاحظة مهمة: ده الاسترجاع من التيرمنال (bench restore) — هو اللي اتجرب واتأكد منه.
# زرار الاسترجاع في الواجهة (Tools ← Restore) لسه مش متختبر، ومتعتمدش عليه.
# =============================================================================
set -uo pipefail

VERSION="2026-12-31"

ok()   { printf '\033[32m[✓]\033[0m %s\n' "$*"; }
info() { printf '[i] %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[✖]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

# ---------------------------------------------------------------- المدخلات
BACKUPS_DIR=""
NEW_SITE=""
SOURCE_SITE=""
VERIFY_SITE=""
ASSUME_YES=0
ALLOW_NO_FILES=0
ADMINPW=""

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    --site) NEW_SITE="${2:-}"; shift 2 ;;
    --source)
      if [ -d "${2:-}" ]; then
        warn "--source بياخد اسم السايت القديم، مش مجلد. هعتبره مجلد النسخ."
        BACKUPS_DIR="${2:-}"; shift 2
      else
        SOURCE_SITE="${2:-}"; shift 2
      fi ;;
    --verify) VERIFY_SITE="${2:-}"; shift 2 ;;
    --allow-no-files) ALLOW_NO_FILES=1; shift ;;
    --admin-password) ADMINPW="${2:-}"; shift 2 ;;
    -*) die "خيار مش معروف: $1 (شوف --help)" ;;
    *) BACKUPS_DIR="$1"; shift ;;
  esac
done

# ---------------------------------------------------------------- المكان
RUN_USER="$(id -un)"
[ "$RUN_USER" = "root" ] && die "شغّل السكربت من حسابك العادي (اللي عليه bench)، مش root."

HOME_DIR="$HOME"
BENCH="$HOME_DIR/frappe/frappe-bench"
if [ ! -d "$BENCH/sites" ]; then
  for cand in /frappe/frappe-bench "/home/$RUN_USER/frappe-bench" /home/*/frappe/frappe-bench; do
    if [ -d "$cand/apps" ] && [ -d "$cand/sites" ]; then BENCH="$cand"; break; fi
  done
fi
[ -d "$BENCH/sites" ] || die "مش لاقي مجلد bench. دوّرت في ~/frappe/frappe-bench و /frappe/frappe-bench."
command -v bench >/dev/null 2>&1 || die "أمر bench مش موجود في PATH. افتح تيرمنال تاني أو اتأكد إن التثبيت كامل."
info "bench: $BENCH"

PW_FILE="$HOME_DIR/erpnext-passwords.txt"

# ---------------------------------------------------------------- باسورد MariaDB root
ROOTPW=""
if [ -s "$PW_FILE" ]; then
  ROOTPW="$(grep '^DBPASS=' "$PW_FILE" | head -1 | cut -d= -f2-)"
fi
if [ -z "$ROOTPW" ]; then
  printf 'اكتب باسورد MariaDB root (مش هيظهر على الشاشة): '
  read -rs ROOTPW
  printf '\n'
fi
[ -n "$ROOTPW" ] || die "محتاج باسورد MariaDB root."

# ---------------------------------------------------------------- دوال مساعدة
db_name() { # site -> db_name
  python3 - "$BENCH/sites/$1/site_config.json" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["db_name"])
PY
}

sql_one() { # site sql -> value
  local site="$1" sql="$2" db v
  db="$(db_name "$site" 2>/dev/null)" || { printf ''; return 1; }
  if command -v mysql >/dev/null 2>&1; then
    v="$(mysql -uroot -p"$ROOTPW" -N -B -e "$sql" "$db" 2>/dev/null | tr -d ' \t')"
    if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  fi
  v="$(cd "$BENCH" && bench --site "$site" mariadb -e "$sql" 2>/dev/null | sed -n '2p' | tr -d ' |')"
  printf '%s' "$v"
}

collect() { # site -> KEY=VALUE lines
  local site="$1"
  echo "Company=$(sql_one "$site" 'SELECT COUNT(*) FROM tabCompany')"
  echo "CompanyName=$(sql_one "$site" 'SELECT name FROM tabCompany ORDER BY creation LIMIT 1')"
  echo "Customer=$(sql_one "$site" 'SELECT COUNT(*) FROM tabCustomer')"
  echo "Item=$(sql_one "$site" 'SELECT COUNT(*) FROM tabItem')"
  echo "SalesInvoice=$(sql_one "$site" 'SELECT COUNT(*) FROM `tabSales Invoice`')"
  echo "SalesInvoiceSubmitted=$(sql_one "$site" 'SELECT COUNT(*) FROM `tabSales Invoice` WHERE docstatus=1')"
  echo "SalesInvoiceTotal=$(sql_one "$site" 'SELECT ROUND(COALESCE(SUM(grand_total),0),2) FROM `tabSales Invoice`')"
  echo "InvoiceItems=$(sql_one "$site" 'SELECT COUNT(*) FROM `tabSales Invoice Item`')"
  echo "GLEntry=$(sql_one "$site" 'SELECT COUNT(*) FROM `tabGL Entry`')"
  echo "User=$(sql_one "$site" 'SELECT COUNT(*) FROM tabUser')"
  echo "File=$(sql_one "$site" 'SELECT COUNT(*) FROM tabFile')"
  echo "PublicFiles=$(ls -1 "$BENCH/sites/$site/public/files" 2>/dev/null | wc -l | tr -d ' ')"
  echo "PrivateFiles=$(ls -1 "$BENCH/sites/$site/private/files" 2>/dev/null | wc -l | tr -d ' ')"
}

label_of() {
  case "$1" in
    Company) printf 'الشركات' ;;
    CompanyName) printf 'اسم الشركة' ;;
    Customer) printf 'العملاء' ;;
    Item) printf 'الأصناف' ;;
    SalesInvoice) printf 'فواتير البيع' ;;
    SalesInvoiceSubmitted) printf 'فواتير مرحّلة' ;;
    SalesInvoiceTotal) printf 'إجمالي الفواتير' ;;
    InvoiceItems) printf 'بنود الفواتير' ;;
    GLEntry) printf 'قيود دفتر الأستاذ' ;;
    User) printf 'المستخدمين' ;;
    File) printf 'سجلات المرفقات' ;;
    PublicFiles) printf 'ملفات عامة' ;;
    PrivateFiles) printf 'ملفات خاصة' ;;
    *) printf '%s' "$1" ;;
  esac
}

print_numbers() { # site label
  local site="$1" label="$2" k v
  printf '\n=== %s (%s) ===\n' "$label" "$site"
  while IFS='=' read -r k v; do
    [ -n "$k" ] || continue
    printf '  %s: %s\n' "$(label_of "$k")" "${v:-(فاضي)}"
  done < <(collect "$site")
}

# ---------------------------------------------------------------- وضع التحقق
if [ -n "$VERIFY_SITE" ]; then
  [ -d "$BENCH/sites/$VERIFY_SITE" ] || die "السايت مش موجود: $VERIFY_SITE"
  print_numbers "$VERIFY_SITE" "أرقام السايت"
  exit 0
fi

# ---------------------------------------------------------------- النسخة
[ -n "$BACKUPS_DIR" ] || BACKUPS_DIR="$HOME_DIR/backups"
[ -d "$BACKUPS_DIR" ] || die "المجلد مش موجود: $BACKUPS_DIR — اعمل mkdir -p $BACKUPS_DIR وحط الأربعة ملفات جواه."

CANDIDATES="$(ls -t "$BACKUPS_DIR"/*-database.sql.gz 2>/dev/null)"
[ -n "$CANDIDATES" ] || die "مفيش ملف *-database.sql.gz في $BACKUPS_DIR."
TOTAL_CANDIDATES="$(printf '%s\n' "$CANDIDATES" | wc -l | tr -d ' ')"

DB_FILE=""; PREFIX=""; FILES_TAR=""; PRIV_TAR=""; CFG_JSON=""
while IFS= read -r cand; do
  [ -n "$cand" ] || continue
  p="${cand%-database.sql.gz}"
  if [ "$ALLOW_NO_FILES" = "1" ] || { [ -f "$p-files.tar" ] && [ -f "$p-private-files.tar" ]; }; then
    DB_FILE="$cand"; PREFIX="$p"; break
  fi
done <<< "$CANDIDATES"

if [ -z "$DB_FILE" ]; then
  DB_FILE="$(printf '%s\n' "$CANDIDATES" | head -1)"
  PREFIX="${DB_FILE%-database.sql.gz}"
  warn "مفيش مجموعة كاملة في $BACKUPS_DIR — أحدث قاعدة هي $(basename "$DB_FILE") ومعهاش ملفات المرفقات."
  warn "المرفقات والصور مش هترجع. لو ده مقصود، شغّل تاني بـ--allow-no-files."
  die "النسخة ناقصة."
fi

[ -f "$PREFIX-files.tar" ] && FILES_TAR="$PREFIX-files.tar"
[ -f "$PREFIX-private-files.tar" ] && PRIV_TAR="$PREFIX-private-files.tar"
[ -f "$PREFIX-site_config_backup.json" ] && CFG_JSON="$PREFIX-site_config_backup.json"

if [ "$TOTAL_CANDIDATES" -gt 1 ]; then
  info "في $TOTAL_CANDIDATES نسخة في المجلد — هختار أحدث مجموعة كاملة: $(basename "$PREFIX")"
fi

SLUG="$(basename "$PREFIX" | sed 's/^[0-9]\{8\}_[0-9]\{6\}-//')"
if [ -z "$SOURCE_SITE" ]; then
  for d in "$BENCH"/sites/*/site_config.json; do
    [ -f "$d" ] || continue
    s="$(basename "$(dirname "$d")")"
    [ "$(printf '%s' "$s" | tr '.' '_')" = "$SLUG" ] && { SOURCE_SITE="$s"; break; }
  done
fi
[ -n "$SOURCE_SITE" ] || SOURCE_SITE="site1.local"

[ -n "$NEW_SITE" ] || NEW_SITE="restored.local"

info "النسخة: $(basename "$DB_FILE")"
info "مجلد النسخة: $BACKUPS_DIR"
info "السايت القديم (للمقارنة): $SOURCE_SITE"
info "السايت الجديد: $NEW_SITE"
printf '\n'
ls -l "$DB_FILE" "${FILES_TAR:-/dev/null}" "${PRIV_TAR:-/dev/null}" "${CFG_JSON:-/dev/null}" 2>/dev/null | sed 's/^/  /'
printf '\n'

if [ -d "$BENCH/sites/$NEW_SITE" ]; then
  die "السايت $NEW_SITE موجود بالفعل. اختار اسم تاني بـ--site name، أو امسحه الأول (bench drop-site $NEW_SITE)."
fi

if [ "$ASSUME_YES" != "1" ]; then
  printf 'هنعمل سايت جديد "%s" ونرجّع عليه النسخة دي. السايت القديم مش هيتلمس. تمام؟ [y/N] ' "$NEW_SITE"
  read -r ANS
  case "$ANS" in y|Y|yes|YES) ;; *) die "اتلغى." ;; esac
fi

# ---------------------------------------------------------------- الأرقام قبل
info "بجمع أرقام السايت القديم..."
BEFORE_FILE="$(mktemp)"
if [ -d "$BENCH/sites/$SOURCE_SITE" ]; then
  collect "$SOURCE_SITE" > "$BEFORE_FILE"
else
  warn "السايت القديم $SOURCE_SITE مش موجود على الجهاز ده — مفيش أرقام 'قبل' للمقارنة."
  : > "$BEFORE_FILE"
fi

# ---------------------------------------------------------------- سايت نضيف
cd "$BENCH" || die "مش قادر أدخل $BENCH"
info "بعمل سايت نضيف $NEW_SITE ..."
NEWPW="${ADMINPW:-$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 12)}"
if ! bench new-site "$NEW_SITE" --db-root-password "$ROOTPW" --admin-password "$NEWPW" --install-app erpnext; then
  die "إنشاء السايت فشل. راجع الرسالة فوق (غالباً باسورد root غلط)."
fi
ok "السايت اتcreّى."
info "باسورد Administrator هيتظبط بعد الاسترجاع (الاسترجاع بيستبدل مستخدم Administrator ببتاع النسخة)."

# ---------------------------------------------------------------- استرجاع
info "برجّع النسخة..."
RESTORE_ARGS=(--force --db-root-password "$ROOTPW")
[ -n "$FILES_TAR" ] && RESTORE_ARGS+=(--with-public-files "$FILES_TAR")
[ -n "$PRIV_TAR" ]  && RESTORE_ARGS+=(--with-private-files "$PRIV_TAR")
if ! bench --site "$NEW_SITE" restore "$DB_FILE" "${RESTORE_ARGS[@]}"; then
  die "الاسترجاع فشل. راجع الرسالة فوق."
fi
ok "الاسترجاع خلص."

# ---------------------------------------------------------------- إعدادات السايت
if [ -n "$CFG_JSON" ]; then
  info "بدمج إعدادات السايت (مفتاح التشفير) ..."
  if python3 - "$BENCH/sites/$NEW_SITE/site_config.json" "$CFG_JSON" <<'PY'
import json, sys
newp, bakp = sys.argv[1], sys.argv[2]
new = json.load(open(newp))
bak = json.load(open(bakp))
merged = dict(new)          # بنبدأ من إعدادات السايت الجديد (فيه كل اللي محتاجه)
merged.update(bak)          # وبعدين قيم النسخة (مفتاح التشفير وأي إعداد جاي من القديم)
for k in ("db_name", "db_password"):   # بس عمرنا ما نوجّه السايت الجديد لقاعدة القديم
    if k in new:
        merged[k] = new[k]
json.dump(merged, open(newp, "w"), indent=1)
PY
  then ok "الإعدادات اتدمجت."
  else warn "دمج الإعدادات فشل — السايت شغال بس الحاجات المشفّرة ممكن متفتحش."
  fi
fi

# ---------------------------------------------------------------- migrate
info "بعمل migrate ..."
bench --site "$NEW_SITE" clear-cache >/dev/null 2>&1
if bench --site "$NEW_SITE" migrate; then ok "migrate نجح."; else warn "migrate رجع خطأ — شوف الرسالة فوق."; fi
bench --site "$NEW_SITE" clear-cache >/dev/null 2>&1

# ---------------------------------------------------------------- باسورد الأدمن
# الاسترجاع بيستبدل صف Administrator ببتاع النسخة، فالباسورد اللي اتحط وقت new-site بيتلغى.
info "بظبط باسورد Administrator على السايت المسترجع ..."
if bench --site "$NEW_SITE" set-admin-password "$NEWPW" >/dev/null 2>&1; then
  ok "باسورد Administrator بقى: $NEWPW"
else
  warn "مش قادر أظبط باسورد Administrator أوتوماتيك. اعمله بإيدك:"
  warn "  bench --site $NEW_SITE set-admin-password"
fi

# ---------------------------------------------------------------- المقارنة
AFTER_FILE="$(mktemp)"
collect "$NEW_SITE" > "$AFTER_FILE"

printf '\n=== المقارنة: قبل (%s) ← بعد (%s) ===\n' "$SOURCE_SITE" "$NEW_SITE"
MISMATCH=0
while IFS='=' read -r k v; do
  [ -n "$k" ] || continue
  a="$(grep "^$k=" "$AFTER_FILE" | head -1 | cut -d= -f2-)"
  if [ -z "$v" ]; then
    mark="-"
  elif [ "$v" = "$a" ]; then
    mark="✓"
  else
    mark="✗"; MISMATCH=$((MISMATCH+1))
  fi
  printf '  %s: قبل=%s  بعد=%s  %s\n' "$(label_of "$k")" "${v:-(—)}" "${a:-(—)}" "$mark"
done < "$BEFORE_FILE"

printf '\n'
if [ ! -s "$BEFORE_FILE" ]; then
  warn "مفيش أرقام 'قبل' (السايت القديم مش على الجهاز ده) — شوف الأرقام فوق واتأكد إنها زي القديم بعينك."
elif [ "$MISMATCH" -eq 0 ]; then
  ok "كل الأرقام مطابقة."
else
  warn "فيه $MISMATCH بند مش مطابق — متحوّلش الناس على السايت الجديد قبل ما تشوف السبب."
fi

cat <<EOF

الخطوات الجاية (بعد ما تتطمن):
  1) افتح السايت الجديد وشوف بعينك: صنف، فاتورة قديمة، وافتح مرفق على فاتورة.
  2) خليه هو الافتراضي:      bench use $NEW_SITE
  3) وقّف الصيانة وابدأ الشغل: bench --site $NEW_SITE set-maintenance-mode off
  4) إعادة تشغيل الخدمة:      sudo systemctl restart erpnext

لو عايز تطبع الأرقام تاني في أي وقت:
  bash $0 --verify $NEW_SITE
EOF

[ "$MISMATCH" -eq 0 ] || exit 1
exit 0
