# نتيجة اختبار نقل السيستم لجهاز جديد

- التاريخ: ٣١ ديسمبر ٢٠٢٦
- التشغيل: `transfer-proof-d` #1 — https://github.com/saifelsheikh300/erpnext-15/actions/runs/52953458516 (commit `6ebd623`)
- ماكينة A: تثبيت ERPNext من الصفر → داتا → نسخة كاملة بالملفات.
- ماكينة B: سيرفر تاني، تثبيت من الصفر → سايت جديد فاضي `restored.local` → استرجاع النسخة عليه.
- إجمالي زمن التشغيل كله (الماكينتين + التثبيت + النسخ + الاسترجاع): **٣٢ دقيقة ١٦ ثانية**

## الأرقام قبل وبعد

| البند | قبل (ماكينة A) | بعد الاسترجاع (ماكينة B) | مطابق؟ |
| --- | --- | --- | --- |
| الشركات | 1 | 1 | ✅ |
| اسم الشركة | SEIFTRADING | SEIFTRADING | ✅ |
| العملاء | 3 | 3 | ✅ |
| الأصناف | 12 | 12 | ✅ |
| فواتير البيع | 3 | 3 | ✅ |
| فواتير مرحّلة (docstatus=1) | 3 | 3 | ✅ |
| إجمالي الفواتير | 5545.00 | 5545.00 | ✅ |
| بنود الفواتير | 7 | 7 | ✅ |
| قيود دفتر الأستاذ (GL) | 6 | 6 | ✅ |
| إجمالي المدين في GL | 5545.00 | 5545.00 | ✅ |
| المستخدمين | 4 | 4 | ✅ |
| سجلات الملفات (File) | 4 | 4 | ✅ |
| ملفات عامة على القرص | 1 | 1 | ✅ |
| ملفات خاصة على القرص | 1 | 1 | ✅ |
| أرقام الفواتير | ACC-SINV-2026-00001..3 | ACC-SINV-2026-00001..3 | ✅ |

**النتيجة: كل الأرقام مطابقة ✅**

## النسخة اللي اتاخدت

| الملف | الحجم | MD5 |
| --- | --- | --- |
| `20261231_132335-site1_local-database.sql.gz` | 1,101,950 بايت | `ff3ec550f43c9ca7e53b8628e7610188` |
| `20261231_132335-site1_local-files.tar` | 10,240 بايت | `fe0434ab68a7e803ec35288eb7fd049a` |
| `20261231_132335-site1_local-private-files.tar` | 10,240 بايت | `b939b037257868472f4f27b00c8a6805` |
| `20261231_132335-site1_local-site_config_backup.json` | 169 بايت | `38c1b020b4b0f5ddd22da6d68faa1f6f` |

## الأزمنة

| الخطوة | الزمن |
| --- | --- |
| تثبيت ERPNext على ماكينة A | ١٦ دقيقة ٥ ثواني |
| أخذ النسخة الكاملة (`bench backup --with-files`) | ٢ ثانية |
| تثبيت ERPNext على ماكينة B | ١٤ دقيقة ٢١ ثانية |
| إنشاء سايت جديد فاضي (`bench new-site`) | ٤٩ ثانية |
| الاسترجاع بالملفات (`bench restore --with-public-files --with-private-files`) | ٦ ثواني |
| `bench migrate` | نجح (`MIGRATE_RC=0`) |
| الإجمالي | ٣٢:١٦ |

## الأوامر اللي اشتغلت

```bash
# على الماكينة القديمة
cd ~/frappe/frappe-bench
bench --site site1.local backup --with-files

# على الماكينة الجديدة (تثبيت نظيف بالأول: bash install-bench-ubuntu.sh)
cd ~/frappe/frappe-bench
ROOTPW=$(grep '^DBPASS=' ~/erpnext-passwords.txt | cut -d= -f2-)   # السكربت بيخلي باسورد MariaDB root = DBPASS
bench new-site restored.local --db-root-password "$ROOTPW" --admin-password '<باسورد مؤقت>' --install-app erpnext

bench --site restored.local restore ~/backups/<التاريخ>-site1_local-database.sql.gz \
  --with-public-files ~/backups/<التاريخ>-site1_local-files.tar \
  --with-private-files ~/backups/<التاريخ>-site1_local-private-files.tar \
  --db-root-password "$ROOTPW" --force

# دمج إعدادات السايت من النسخة (مفتاح التشفير) مع الاحتفاظ باسم وقاعدة السايت الجديد
python3 - <<'PY'
import json
new = json.load(open('/home/<user>/frappe/frappe-bench/sites/restored.local/site_config.json'))
bak = json.load(open('/home/<user>/backups/<التاريخ>-site1_local-site_config_backup.json'))
keep = {k: new[k] for k in ('db_name', 'db_password') if k in new}
bak.update(keep)
json.dump(bak, open('/home/<user>/frappe/frappe-bench/sites/restored.local/site_config.json', 'w'), indent=1)
PY

bench --site restored.local clear-cache
bench --site restored.local migrate
bench --site restored.local clear-cache
```

## ملاحظات من التشغيل

- الاسترجاع بينشئ قاعدة بيانات السايت الجديد لوحده، والملفات بتتفك في `sites/restored.local/public/files` و`private/files`.
- الأبلكيشنز المخصصة (accounting_extras, eta_compliance, hrms, eo_bridge...) ظهرت على السايت المسترجع بعد الاسترجاع والـmigrate، لأنها متسطّبة في نفس الـbench.
- تطبيق ERPNext بيرفض ملفات PDF مش سليمة عند الرفع (بيقراها بـpypdf)، وده مالوش علاقة بالنسخ والاسترجاع.
