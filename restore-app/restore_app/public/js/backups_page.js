// زرار «خُد نسخة احتياطية» على صفحة النسخ الاحتياطية (/app/backups).
// ERPNext v15 مفيهوش زرار نسخة في الواجهة (الصفحة فيها ٣ أزرار بس)، فالتطبيق
// بيضيف الزرار ده عشان المستخدم ياخد نسخة كاملة (قاعدة + ملفات) من غير تيرمنال.
(function () {
	var LABEL = __("خُد نسخة احتياطية");
	var RUNNING = __("بجهّز النسخة الاحتياطية… (قاعدة + ملفات)");

	function currentPage() {
		try {
			if (window.cur_page && window.cur_page.add_inner_button) return window.cur_page;
			if (frappe.container && frappe.container.page && frappe.container.page.add_inner_button) {
				return frappe.container.page;
			}
		} catch (e) {
			/* ما نكسرش الصفحة */
		}
		return null;
	}

	function fmtSize(bytes) {
		if (!bytes && bytes !== 0) return "";
		if (bytes >= 1048576) return Math.round((bytes / 1048576) * 10) / 10 + " MB";
		if (bytes >= 1024) return Math.round(bytes / 1024) + " KB";
		return bytes + " B";
	}

	function takeBackup() {
		frappe.confirm(
			__("هنعمل نسخة كاملة: قاعدة البيانات + الملفات. نكمل؟"),
			function () {
				frappe.dom.freeze(RUNNING);
				frappe
					.xcall("restore_app.api.take_backup", { with_files: 1 })
					.then(function (r) {
						frappe.dom.unfreeze();
						var files = (r && r.files) || [];
						var html = files
							.map(function (f) {
								return (
									'<div style="margin:4px 0"><a href="' +
									frappe.utils.escape_html(f.url) +
									'" target="_blank">' +
									frappe.utils.escape_html(f.name) +
									"</a> — " +
									fmtSize(f.size) +
									"</div>"
								);
							})
							.join("");
						frappe.msgprint({
							title: __("النسخة جاهزة"),
							indicator: "green",
							message:
								html +
								'<div class="text-muted" style="margin-top:8px">' +
								__(
									"نزّل التلات ملفات: قاعدة البيانات + المرفقات العامة + المرفقات الخاصة."
								) +
								"</div>",
						});
					})
					.catch(function (err) {
						frappe.dom.unfreeze();
						var msg =
							(err && (err.message || err._server_messages)) ||
							__("النسخة فشلت — شوف لوج السيرفر");
						frappe.msgprint({
							title: __("النسخة ما اتعملتش"),
							indicator: "red",
							message: msg,
						});
					});
			}
		);
	}

	function addButton() {
		try {
			var route = frappe.get_route ? frappe.get_route() : [];
			if (!route || route[0] !== "backups") return;
		} catch (e) {
			return;
		}
		var page = currentPage();
		if (page) {
			if (page.__eo_backup_button) return;
			page.__eo_backup_button = 1;
			page.set_primary_action(LABEL, takeBackup);
			return;
		}
		if (document.querySelector("#eo-take-backup")) return;
		var host =
			document.querySelector(".page-head .page-actions") || document.querySelector(".page-head");
		if (!host) return;
		var b = document.createElement("button");
		b.id = "eo-take-backup";
		b.className = "btn btn-primary btn-sm";
		b.textContent = LABEL;
		b.onclick = takeBackup;
		host.appendChild(b);
	}

	$(document).on("page-change", function () {
		setTimeout(addButton, 700);
		setTimeout(addButton, 1800);
	});
	$(document).ready(function () {
		setTimeout(addButton, 1200);
	});
})();
