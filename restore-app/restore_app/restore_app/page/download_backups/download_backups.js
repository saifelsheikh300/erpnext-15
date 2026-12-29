frappe.pages["download_backups"].on_page_load = function (wrapper) {
	const page = frappe.ui.make_app_page({
		parent: wrapper,
		title: "تحميل النسخ",
		single_column: true,
	});
	const $body = $(page.body);
	$body.html('<div class="text-muted" style="padding:1rem">بيتحمّل…</div>');

	function render() {
		frappe.call({
			method: "restore_app.api.list_backups",
			callback(r) {
				const rows = r.message || [];
				if (!rows.length) {
					$body.html('<div class="text-muted" style="padding:1rem">مفيش نسخ على السيرفر. اضغط «نسخة جديدة» فوق.</div>');
					return;
				}
				let html = '<table class="table table-bordered" style="max-width:900px"><thead><tr>' +
					'<th>الملف</th><th>التاريخ</th><th>الحجم</th><th></th></tr></thead><tbody>';
				rows.forEach(function (row) {
					const url = "/api/method/restore_app.api.download_backup?name=" + encodeURIComponent(row.name);
					html += '<tr><td dir="ltr" style="text-align:left">' + frappe.utils.escape_html(row.name) + '</td>' +
						'<td>' + frappe.utils.escape_html(row.modified) + '</td>' +
						'<td dir="ltr" style="text-align:left">' + frappe.utils.escape_html(row.size_label) + '</td>' +
						'<td><a class="btn btn-xs btn-default" href="' + url + '">تحميل</a></td></tr>';
				});
				html += '</tbody></table>' +
					'<p class="text-muted" style="max-width:900px;line-height:1.9">' +
					'نزّل ملف قاعدة البيانات <code dir="ltr">*-database.sql.gz</code> ومعاه ملف المرفقات ' +
					'<code dir="ltr">*-files.tar</code> و<code dir="ltr">*-private-files.tar</code>. ' +
					'الملفات لازم تيجي بنفس الحجم المكتوب في الجدول — لو الحجم مختلف، التحميل مقطوع، نزّله تاني. ' +
					'وعشان ترجّع الداتا: افتح «استيراد النسخة» وارفع ملف قاعدة البيانات.' +
					'</p>';
				$body.html(html);
			},
		});
	}

	page.add_inner_button("نسخة جديدة", function () {
		frappe.show_alert({ message: "بنعمل نسخة…", indicator: "orange" });
		frappe.call({
			method: "restore_app.api.create_backup",
			callback() {
				render();
				frappe.show_alert({ message: "النسخة جاهزة", indicator: "green" });
			},
		});
	});
	page.add_inner_button("استيراد النسخة", function () {
		frappe.set_route("restore_backups");
	});
	render();
};
