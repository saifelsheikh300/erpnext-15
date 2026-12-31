# نقل السيستم لجهاز جديد

## ⚠️ اقرأ ده الأول

**زرار الاسترجاع في الواجهة (Tools ← Restore) لسه مش متختبر.** اللي اتجرب واتأكد منه بالأرقام هو الاسترجاع من التيرمنال بالسكربت اللي تحت. لو رجّعت من الواجهة، إنت بتجرب حاجة معملناش عليها اختبار — وده بالظبط اللي بوّظ الداتا قبل كده.

الطريقة الموثقة هنا اتجربت على ماكينتين منفصلتين: نسخة كاملة من داتا شغّالة، واسترجاعها على سايت نضيف على ماكينة تانية، وكل الأرقام طابقت (شركة، عملاء، أصناف، فواتير مرحّلة، بنود، قيود دفتر الأستاذ، مستخدمين، مرفقات). التفاصيل: `transfer-proof/RESULT-final.md` في فرع `transfer-proof`.

## الخطوات (٤ خطوات)

### ١) على الجهاز القديم: خد نسخة كاملة

من الواجهة: **Tools ← Backup** ← علّم على **Backup with files** ← **Take Backup**.
أو من التيرمنال: `bench --site site1.local backup --with-files`

هتلاقي ٤ ملفات في `~/frappe/frappe-bench/sites/site1.local/private/backups/`:

| الملف | إيه فيه |
| --- | --- |
| `*-database.sql.gz` | قاعدة البيانات |
| `*-files.tar` | المرفقات العامة |
| `*-private-files.tar` | المرفقات الخاصة |
| `*-site_config_backup.json` | إعدادات السايت (مفتاح التشفير) |

> دروب بوكس بياخد ملفين بس (القاعدة والإعدادات). المرفقات مش بتروح دروب بوكس — لازم تنقلهم بإيدك.

### ٢) انقل الأربعة ملفات للجهاز الجديد

حطهم في مجلد واحد، مثلاً:

```
~/backups/
```

### ٣) على الجهاز الجديد: ثبّت الأول

```bash
bash install-bench-ubuntu.sh
```

نفس الإصدار على الجهازين. التثبيت بياخد حوالي ١٥ دقيقة.

### ٤) شغّل سكربت النقل (سطر واحد)

```bash
curl -fsSL -o ~/restore-on-new-pc.sh https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/item-codes-v1/customizations/restore-on-new-pc.sh && bash ~/restore-on-new-pc.sh
```

السكربت بيعمل كل حاجة لوحده:

1. بيلاقي أحدث نسخة كاملة في `~/backups` (أو في المجلد اللي تمرّره).
2. بيجمع أرقام السايت القديم.
3. بيعمل سايت جديد نضيف (`restored.local`) — من غير ما يلمس السايت القديم.
4. بيرجّع النسخة عليه بالملفات.
5. بيدمج `site_config` (مفتاح التشفير) مع سيب قاعدة السايت الجديد.
6. بيعمل `migrate`.
7. بيظبط باسورد Administrator على السايت الجديد ويطبعه لك (لأن الاسترجاع بيستبدل مستخدم Administrator ببتاع النسخة — يعني الباسورد اللي تكتبه وقت `new-site` بيتلغى).
8. بيطبع جدول الأرقام قبل/بعد، وبيرجع بخطأ لو فيه أي فرق.

مفيش متغيرات تكتبها بإيدك. هو بيسألك سؤال تأكيد واحد بس، وباسورد MariaDB root بيجيبه لوحده من `~/erpnext-passwords.txt`.

## التحقق في أي وقت

```bash
bash ~/restore-on-new-pc.sh --verify restored.local
```

بيطبع: الشركات، العملاء، الأصناف، الفواتير، الفواتير المرحّلة، إجمالي الفواتير، بنود الفواتير، قيود دفتر الأستاذ، المستخدمين، وسجلات المرفقات + عدد الملفات على القرص. قارنها بالقديم.

وبعد كده افتح السايت بعينك: صنف، فاتورة قديمة، وافتح مرفق على فاتورة.

## بعد ما تتطمن

```bash
bench use restored.local
bench --site restored.local set-maintenance-mode off
sudo systemctl restart erpnext
```

باسورد Administrator بيبقى اللي السكربت طبعه في الآخر. لو عايز تحدده إنت، شغّله بـ`--admin-password 'كلمتك'`، أو غيّره بعد كده بـ`bench --site restored.local set-admin-password`.

## دروس من الاختبار

- **الملفات مش بتيجي مع الداتابيز.** لو نسيت `files.tar`، الفواتير هتفضل موجودة والمرفقات تختفي — والأرقام هتبان مظبوطة وهي مش مظبوطة.
- **الاسترجاع بيمسح قاعدة بيانات السايت اللي بترجّع عليه** — عشان كده بنرجّع على سايت نضيف.
- **باسورد MariaDB root** هو نفسه `DBPASS` اللي في `~/erpnext-passwords.txt` (السكربت بيظبطه كده وقت التثبيت).
- **مفتاح التشفير**: من غير دمج `site_config_backup.json`، الحاجات المشفّرة (باسوردات الإيميل والتكاملات) مش هتفتح.
- **الأبلكيشنز المخصصة** (accounting_extras, eta_compliance, shipping_custody, hrms, eo_bridge) بترجع مع الاسترجاع والـmigrate لأنها متسطّبة في نفس الـbench.

## الأوامر بالتفصيل (لو حبيت تعملها بإيدك)

```bash
cd ~/frappe/frappe-bench
ROOTPW=$(grep '^DBPASS=' ~/erpnext-passwords.txt | cut -d= -f2-)

# ١) سايت نضيف
bench new-site restored.local --db-root-password "$ROOTPW" --admin-password 'PASSWORD' --install-app erpnext

# ٢) استرجاع بالملفات
bench --site restored.local restore ~/backups/XXXX-site1_local-database.sql.gz \
  --with-public-files ~/backups/XXXX-site1_local-files.tar \
  --with-private-files ~/backups/XXXX-site1_local-private-files.tar \
  --db-root-password "$ROOTPW" --force

# ٣) migrate
bench --site restored.local clear-cache
bench --site restored.local migrate
```

الأرقام اللي في الاختبار: النسخ ٢ ثانية، السايت النضيف ٤٩ ثانية، الاسترجاع ٦ ثواني، التثبيت ١٤–١٦ دقيقة، وإجمالي العملية ٣٢ دقيقة على ماكينتين.
