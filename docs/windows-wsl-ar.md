# تسطيب ERPNext على ويندوز ١٠ (عن طريق WSL)

الصفحة دي فيها الخطوات بس. مفيش أوامر في تليجرام، كل حاجة هنا.
جهازك مفيهوش أي توزيعة لينكس لسه، فالخطوة ١ بتسطّب أوبونتو نفسها الأول.

## قبل ما تبدأ

- ويندوز ١٠ نسخة 64-bit (تحديث 2004 أو أحدث)، وذاكرة 8 جيجا أو أكتر (الأفضل 16).
- مساحة فاضية 30 جيجا على الأقل.
- إنترنت ثابت، لأن التحميل بياخد وقت.

## ١) تسطيب أوبونتو جوه ويندوز (مرة واحدة بس)

1. دوس زرار Start واكتب `PowerShell`.
2. كليك يمين على **Windows PowerShell** واختار **Run as administrator**.
3. اكتب الأمر ده وادوس Enter:

```
wsl --install -d Ubuntu
```

4. استنى التحميل يخلص، وبعدين اعمل **Restart** للجهاز.
5. بعد ما الجهاز يقوم، هتلاقي نافذة **Ubuntu** فتحت لوحدها (لو مفتحتش، دور عليها في Start).
6. أول مرة هيسألك عن **username** و **password** لأوبونتو. اكتبهم واحفظهم في مكان آمن. الباسورد مش بيظهر وانت بتكتبه، ده طبيعي.
7. للتأكد إن كل حاجة تمام، اكتب في PowerShell: `wsl -l -v` ولازم تشوف Ubuntu وجنبها رقم **2**.

## ٢) تسطيب البرنامج (أمر واحد)

في نافذة **Ubuntu** (مش PowerShell) اكتب الأمر ده مرة واحدة:

```
curl -fsSLO https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/flow-realtime-v2/install-erpnext-wsl.sh && bash install-erpnext-wsl.sh
```

- السكربت بيسألك على باسورد الأوبونتو في الأول، اكتبه.
- التسطيب بياخد من ساعة لتلاتة حسب سرعة النت والجهاز.
- لو النافذة اتقفلت أو التحميل وقف، شغّل نفس الأمر تاني وهو بيكمّل من مكانه.

## ٢-ب) لو السكربت قال لك «فعّلنا systemd»

ده بيحصل أول مرة على ويندوز ١٠. معناه إن السكربت ظبط الإعدادات لكن لازم أوبونتو تعيد التشغيل عشان systemd يشتغل، وده **مش فشل**:

1. افتح **PowerShell** (مش أوبونتو) واكتب: `wsl --shutdown`
2. استنى ١٠ ثواني، وافتح **Ubuntu** تاني.
3. شغّل نفس أمر التسطيب اللي في الخطوة ٢ تاني. هيكمّل من مكانه.

## ٣) بعد ما يخلص

1. الباسوردات بتتسجل في ملف: `~/erpnext-passwords.txt`
   تشوفه بأمر: `cat ~/erpnext-passwords.txt`
2. افتح المتصفح على ويندوز واكتب: `http://localhost:8000`
3. هتظهر شاشة تسجيل الدخول. اكتب **Administrator** والباسورد اللي في الملف.
4. بعد الدخول هتفتح شاشة إعداد ERPNext: اختار اللغة **العربية**، الدولة **مصر**، المنطقة الزمنية **Africa/Cairo**، العملة **EGP**، وبعدين كمّل البيانات (اسم الشركة، السنة المالية، بياناتك).
5. بعد ما تخلص الإعداد، هيفتح الديسك.

## ٤) إزاي تفتح الموقع تاني بعد ما تقفل النافذة أو تعمل restart

- **بعد ما تقفل نافذة Ubuntu (من غير restart للويندوز):** الموقع بيقف بعد حوالي ١٠ ثواني، لأن ويندوز بيقفل أوبونتو لوحدها لما مفيش نافذة مفتوحة.
  ترجّعه بأحد الطريقتين:
  - اضغط `Win+R` واكتب:
    `wscript "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\start-erpnext-on-logon.vbs"`
    واستنى دقيقة، وبعدها افتح `http://localhost:8000`
  - أو افتح Ubuntu واكتب: `sudo systemctl start erpnext-redis erpnext erpnext-worker erpnext-scheduler`
- **بعد restart للويندوز:** الموقع بيرجع لوحده بعد دقيقة–تلاتة من تسجيل الدخول.
- **لو عايز تتأكد إن كل حاجة تمام:** في Ubuntu اكتب `bash ~/doctor.sh`

## لو حصلت مشكلة

- **`wsl` مش معروف**: الويندوز قديم شوية، شغّل `wsl --update` في PowerShell كـAdministrator.
- **الشات بيقول «التحديث المباشر مش متاح للمحادثة دي»**: ده منفذ التحديث المباشر (socket.io). على WSL لازم الخدمة تكون شغالة والمنفذ 9000 يوصل من ويندوز:
  - `sudo systemctl status erpnext-socketio` → لازم `active (running)`، ولو واقفة `sudo systemctl restart erpnext-socketio`.
  - `ss -ltnp | grep 9000` لازم يبان فيه سطر.
  - `bench --site site1.local get-config socketio_port` لازم يطلع `9000`، و`get-config dev_server` لازم يطلع `1`.
  - لو لسه مش شغال، من PowerShell كمسؤول: `netsh interface portproxy add v4tov4 listenport=9000 listenaddress=127.0.0.1 connectport=9000 connectaddress=127.0.0.1` (WSL2 عادة بيعمل forwarding لوحده، وده احتياطي).
- **الموقع مش بيفتح على localhost:8000**: في نافذة أوبونتو اكتب `bash ~/doctor.sh` وشوف التقرير، أو اكتب `sudo systemctl start erpnext-redis erpnext erpnext-worker erpnext-scheduler`.
- **عايز تشغّل التسطيب من الأول**: اكتب `rm -rf ~/frappe ~/src ~/zips` وبعدين شغّل الأمر بتاع الخطوة ٢ تاني.
