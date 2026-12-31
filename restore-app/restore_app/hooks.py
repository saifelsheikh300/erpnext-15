app_name = "restore_app"
app_title = "Restore App"
app_publisher = "saifelsheikh300"
app_description = "استرجاع نسخة احتياطية من داخل ERPNext"
app_email = "saifelsheikh300@users.noreply.github.com"
app_license = "mit"
app_version = "0.0.1"

after_install = "restore_app.setup.after_install"
after_migrate = "restore_app.setup.after_migrate"

# لو استرجاع اتقطع وساب الموقع شاور على قاعدة مؤقتة، نرجّعه في أول فرصة
# (قبل أي قراءة من قاعدة على أول طلب)
before_request = [
	"restore_app.restore_app.doctype.database_restore.database_restore.recover_if_stuck"
]
scheduler_events = {
	"all": [
		"restore_app.restore_app.doctype.database_restore.database_restore.recover_if_stuck"
	],
	"hourly": [
		"restore_app.restore_app.doctype.database_restore.database_restore.recover_if_stuck"
	],
}

fixtures = [
	{"dt": "Workspace", "filters": [["name", "=", "النسخ الاحتياطية"]]}
]

# زرار «خُد نسخة احتياطية» على صفحة /app/backups (ERPNext v15 مفيهوش زرار نسخة في الواجهة)
page_js = {
	"backups": "public/js/backups_page.js"
}
