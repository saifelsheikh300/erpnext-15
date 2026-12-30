// Item code preview: hierarchical (root 2 + sub 2 [+ sub-sub 2] + serial 4) or plain serial, mode from Stock Settings.
// بيقرا كل الفئات مرة واحدة ويبني البادئة من الجذر للورقة، وبعدها بيجيب أكبر مسلسل.
function shrh_plain_code(frm) {
	frappe.call({
		method: "frappe.client.get_list",
		args: { doctype: "Item", filters: { item_code: ["like", "0%"] }, fields: ["item_code"], limit_page_length: 0 },
		callback: function (l) {
			var max = 0;
			(l.message || []).forEach(function (it) {
				var c = String(it.item_code);
				if (/^\d{4}$/.test(c)) { var n = parseInt(c, 10); if (n > max) max = n; }
			});
			var code = String(max + 1).padStart(4, "0");
			frm.set_value("item_code", code);
			frappe.show_alert({ message: "كود السلعة: " + code, indicator: "green" });
		}
	});
}

function shrh_set_code(frm, prefix) {
	frappe.call({
		method: "frappe.client.get_list",
		args: { doctype: "Item", filters: { item_code: ["like", prefix + "%"] }, fields: ["item_code"], limit_page_length: 0 },
		callback: function (l) {
			var max = 0;
			(l.message || []).forEach(function (it) {
				var t = String(it.item_code).slice(prefix.length);
				if (/^\d+$/.test(t)) { var n = parseInt(t, 10); if (n > max) max = n; }
			});
			var code = prefix + String(max + 1).padStart(4, "0");
			frm.set_value("item_code", code);
			frappe.show_alert({ message: "كود السلعة: " + code, indicator: "green" });
		}
	});
}

function shrh_preview_code(frm) {
	if (!frm.is_new() || frm.doc.item_code) return;
	frappe.call({
		method: "frappe.client.get_single_value",
		args: { doctype: "Stock Settings", field: "custom_item_code_mode" },
		callback: function (m) {
			if ((m.message || "Hierarchical") === "Plain") { shrh_plain_code(frm); return; }
			if (!frm.doc.item_group) return;
			frappe.call({
				method: "frappe.client.get_list",
				args: {
					doctype: "Item Group",
					fields: ["name", "parent_item_group", "custom_item_group_code"],
					limit_page_length: 0
				},
				callback: function (r) {
					var rows = r.message || [];
					var byName = {};
					rows.forEach(function (x) { byName[x.name] = x; });
					var codes = [];
					var cur = frm.doc.item_group;
					var guard = 0;
					while (cur && guard < 8) {
						var row = byName[cur];
						if (!row) break;
						var cd = (row.custom_item_group_code || "").trim();
						if (cd && row.parent_item_group) codes.push(cd);
						cur = row.parent_item_group;
						guard += 1;
					}
					console.log("SHRH_CODES=" + JSON.stringify(codes));
					if (!codes.length) return;
					var prefix = codes.slice().reverse().join("");
					console.log("SHRH_PREFIX=" + prefix);
					shrh_set_code(frm, prefix);
				}
			});
		}
	});
}

frappe.ui.form.on("Item", {
	item_group: function (frm) { shrh_preview_code(frm); },
	refresh: function (frm) { shrh_preview_code(frm); }
});
