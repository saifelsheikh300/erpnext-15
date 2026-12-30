# لقطات الشاشة

الملف | المشهد | الوصف
--- | --- | ---
01.png | قائمة الأصناف | قائمة الأصناف بالأكواد الهرمية
02.png | إضافة صنف | الاسم والكود اللي اتولد لوحده من السكربت
03.png | الاحتفاظ بالمخزون | تقرير أرصدة المخزون
04.png | الأسعار | قائمة أسعار الأصناف
05.png | استيراد البيانات | إضافة استيراد جديد: مجموعة صنف + إدخال سجلات جديدة
06.png | رفع ملف الفئات | ملف الفئات + مطابقة الأعمدة
07.png | نتيجة الاستيراد | Success + لوج الأكواد اللي اتولدت
08.png | قائمة الأصناف بعد الاستيراد | الأكواد الهرمية بعد الاستيراد

## ملاحظات التشغيل
- قائمة الأصناف: page.waitForSelector: Timeout 60000ms exceeded.
Call log:
  - waiting for locator('.list-row, .grid-row') to be visible

- إضافة صنف: locator.click: Timeout 60000ms exceeded.
Call log:
  - waiting for locator('[data-fieldname="item_name"] input').first()

- استيراد البيانات: locator.click: Timeout 60000ms exceeded.
Call log:
  - waiting for locator('[data-fieldname="reference_doctype"] input').first()

- رفع ملف الفئات: page.setInputFiles: Timeout 60000ms exceeded.
Call log:
  - waiting for locator('input[type=file]')

- نتيجة الاستيراد: locator.click: Timeout 60000ms exceeded.
Call log:
  - waiting for getByText(/بدء الاستيراد|Start Import/i).first()

- قائمة الأصناف بعد الاستيراد: page.waitForSelector: Timeout 60000ms exceeded.
Call log:
  - waiting for locator('.list-row, .grid-row') to be visible

