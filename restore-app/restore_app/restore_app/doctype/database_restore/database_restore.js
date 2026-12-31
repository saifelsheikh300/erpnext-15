const RUNNING_TEXT = __("جاري الاسترجاع… متعملش تحديث للصفحة");

frappe.ui.form.on("Database Restore", {
    refresh(frm) {
        if (frm.is_new()) return;

        // زرار واحد بس: الزرار الأساسي بتاع الفورم (primary action) اللي Frappe
        // بيرسمه في مكان الحفظ. كان فيه كمان add_custom_button بنفس الاسم،
        // فكان بيطلع زرارين «ابدأ الاسترجاع» جنب بعض — الزيادة اتشالت.
        frm.page.set_primary_action(__("ابدأ الاسترجاع"), () => start_restore_ui(frm));

        // ممنوع أي reload للفورم أثناء الاسترجاع: الداتابيز بتتبدّل تحت والصفحة
        // بتطلع مودال خطأ أحمر (tabSingles doesn't exist) في وش المستخدم.
        if (frm.doc.status === "جاري" || frm.doc.status === "قيد الانتظار") {
            show_running_banner(frm);
            watch_status(frm);
        }
    },
});

function show_running_banner(frm) {
    frm.dashboard.clear_headline();
    frm.dashboard.set_headline(`<span class="indicator-pill orange">${RUNNING_TEXT}</span>`);
}

function start_restore_ui(frm) {
    frappe.show_alert({ message: __("بدأنا تنفيذ الطلب…"), indicator: "blue" });

    frappe.confirm(
        __(
            "الاسترجاع هيعمل قاعدة جديدة ويستورد النسخة فيها، وموقعك الحالي هيفضل زي ما هو لحد ما نتأكد إن النسخة سليمة. هنعمل نسخة أمان الأول كمان. نكمل؟"
        ),
        () => {
            frappe.dom.freeze(__("بجهّز الطلب…"));
            frappe
                .xcall(
                    "restore_app.restore_app.doctype.database_restore.database_restore.enqueue_restore",
                    { docname: frm.doc.name }
                )
                .then(() => {
                    frappe.show_alert(
                        { message: __("الاسترجاع بدأ — سيب الصفحة زي ما هي"), indicator: "green" },
                        7
                    );
                    frappe.dom.unfreeze();
                    show_running_banner(frm);
                    watch_status(frm);
                })
                .catch((err) => {
                    const msg =
                        (err && (err.message || err._server_messages)) ||
                        __("مش قادر أبدأ الاسترجاع — شوف لوج السيرفر");
                    frappe.msgprint({
                        title: __("الاسترجاع ما بدأش"),
                        message: msg,
                        indicator: "red",
                    });
                })
                .finally(() => {
                    frappe.dom.unfreeze();
                });
        },
        () => {
            frappe.show_alert({ message: __("اتلغى"), indicator: "gray" });
        }
    );
}

// poll هادي: أي خطأ أثناء تبديل الداتابيز بيتبلع بصمت، ومفيش reload للفورم
// غير لما الحالة توصل لحالة نهائية.
function watch_status(frm) {
    if (frm.__eo_restore_watch) return;
    frm.__eo_restore_watch = true;

    const started_at = Date.now();
    let warned_pending = false;
    const tick = () => {
        frappe.db
            .get_value("Database Restore", frm.doc.name, ["status", "log", "reason"])
            .then((r) => {
                const row = (r && r.message) || {};
                const status = row.status;
                if (status && status !== frm.doc.status) {
                    frm.doc.status = status;
                    frm.refresh_field("status");
                }
                if (typeof row.log === "string" && row.log !== frm.doc.log) {
                    frm.doc.log = row.log;
                    frm.refresh_field("log");
                }
                if (typeof row.reason === "string" && row.reason !== frm.doc.reason) {
                    frm.doc.reason = row.reason;
                    frm.refresh_field("reason");
                }
                if (
                    status === "قيد الانتظار" &&
                    !warned_pending &&
                    Date.now() - started_at > 60000
                ) {
                    warned_pending = true;
                    frappe.msgprint({
                        title: __("الطلب لسه في الانتظار"),
                        indicator: "orange",
                        message: __(
                            "الاسترجاع بيشتغل جوه خدمة الموقع نفسها من غير طابور خلفي. لو الحالة فضلت «قيد الانتظار» أكتر من دقيقة، يبقى الكود على السيرفر قديم أو الخدمة اتعادت — شوف لوج السيرفر."
                        ),
                    });
                }
                const finished =
                    status === "نجح" ||
                    status === "نجح مع ملاحظات" ||
                    status === "فشل" ||
                    status === "الملف غير صالح";
                if (finished) {
                    frm.__eo_restore_watch = false;
                    let message = __("الاسترجاع خلص بحالة: ") + status;
                    let indicator = "red";
                    if (status === "نجح") {
                        message = __("الاسترجاع خلص بنجاح");
                        indicator = "green";
                    } else if (status === "نجح مع ملاحظات") {
                        message = __(
                            "الاسترجاع تم، بس فيه خطوات محتاجة تدخل — شوف الـLog في المستند"
                        );
                        indicator = "orange";
                    }
                    frappe.show_alert({ message: message, indicator: indicator }, 12);
                    frm.reload_doc();
                    return;
                }
                setTimeout(tick, 15000);
            })
            .catch(() => {
                // الداتابيز بتتبدّل — نتجاهل الخطأ ونحاول تاني بهدوء
                setTimeout(tick, 15000);
            });
    };

    setTimeout(tick, 15000);
}
