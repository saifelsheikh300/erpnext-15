// زرار «تنزيل نسخة احتياطية» بيخدم الملف الأصلي من private/backups عن طريق
// restore_app.api.download_backup (بيتحقق من الحجم، ومش بيكتب نسخة وسيطة).
(function () {
  function patchLinks() {
    try {
      var route = frappe.get_route ? frappe.get_route() : [];
      if (!route || route[0] !== "backups") return;
      document.querySelectorAll("a.download-backup-card, a[href^='/backups/']").forEach(function (a) {
        var href = a.getAttribute("href") || "";
        var m = href.match(/\/backups\/(.+)$/);
        if (!m || a.dataset.restorePatched) return;
        a.dataset.restorePatched = "1";
        a.setAttribute(
          "href",
          "/api/method/restore_app.api.download_backup?filename=" + encodeURIComponent(m[1])
        );
      });
    } catch (e) {
      /* ما نكسرش الصفحة */
    }
  }
  $(document).on("page-change", function () {
    setTimeout(patchLinks, 700);
    setTimeout(patchLinks, 2000);
  });
  $(document).ready(function () {
    setTimeout(patchLinks, 1500);
  });
})();
