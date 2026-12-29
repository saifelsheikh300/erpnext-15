# قواعد المساهمة

## ١) أي عملية على قاعدة البيانات: نسخة قبلها، ورجوع لو فشلت

ده مش اختياري. في ٢٩/١٢/٢٠٢٦ زرار «استيراد النسخة الاحتياطية» في الواجهة مسح قاعدة
`site1.local` على جهاز المستخدم، لأن `bench restore --force` بينده
`_new_site(force=True)` → `setup_database(force=True)` اللي بيعمل
`DROP DATABASE` **قبل** ما يستورد، ومفيش أي rollback في frappe.

أي كود (Python أو JS أو shell) بيعمل أي حاجة من دول لازم يلتزم بالقواعد الستة:

1. **نسخة من `site_config.json`** قبل أي تعديل، وترجيعها لو أي خطوة فشلت.
2. **مفيش `DROP` على قاعدة السايت الأصلية.** الاسترجاع بيتم في قاعدة جديدة تمامًا
   (`<site>_rst_<hash>`)، والقاعدة الأصلية بتفضل زي ما هي.
3. **التبديل بعد التحقق بس:** عدد الجداول + وجود `tabUser` و`tabCompany` و`tabSingles`
   وفيهم صفوف. التحقق الفاشل = مفيش تبديل.
4. **علامة على القرص:** قبل التبديل اكتب `site_config.json.pre-restore`. لو العملية
   اتقطعت (الـworker مات)، الملف ده هو اللي بيرجّع السايت.
5. **تنظيف:** القواعد والمستخدمين المؤقتين بيتشالوا بعد الفشل، واللوج بيقول اتحذف إيه.
6. **ممنوع تشغيل حاجة زي دي من غير باسورد root معروف.** لو مش موجود → وقّف قبل أي لمس.

المرجع الحالي للتنفيذ: `restore-app/restore_app/restore_app/doctype/database_restore/database_restore.py`
(`_temp_db_name`, `_write_site_config`, `_verify_restored_db`, `_drop_temp_db`,
`_recover_interrupted_restore`).

## ٢) أدوات الإنقاذ

`fix-site-config.sh` في جذر الفرع:

```
bash fix-site-config.sh --list                  # جرد القواعد والنسخ
bash fix-site-config.sh --db <db_name>          # خلّي السايت يشاور على قاعدة موجودة + ظبط الصلاحيات
bash fix-site-config.sh --rollback              # رجّع site_config من .pre-restore
bash fix-site-config.sh --cleanup-temp [--yes]  # اعرض/اشيل القواعد المؤقتة
```

## ٣) زرار الاسترجاع من الواجهة

متعطّل افتراضيًا (`enable_database_restore_ui` مش موجود = مقفول). مايتفتحش غير بعد ما
اختبار `.github/workflows/restore-safety.yml` يعدي: استرجاع ناجح + استرجاع فاشل متعمد
بيتأكد إن القاعدة الأصلية لسه موجودة و`site_config.json` رجع زي ما كان.

## ٤) التخصيص على السايت

أي تخصيص بيتظبط على السايت لازم يتكتب في السكربت في نفس الوقت — مفيش تخصيص يدوي.
