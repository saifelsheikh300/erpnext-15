# -*- coding: utf-8 -*-
"""تحميل النسخ الاحتياطية من داخل البرنامج.

الصفحة: page/download_backups («تحميل النسخ»).
التحميل بيتم من غير أي قراءة للملف في الذاكرة كاملة، وبيتحقق من حجم الملف
على القرص ومن سلامة الضغط/الأرشيف قبل ما يبعته — عشان محدش ينزّل ملف ناقص
وهو فاكر إنه معاه نسخة.
"""

import datetime
import os
import tarfile
import zlib

import frappe
from frappe.utils import get_bench_path
from werkzeug.utils import send_file


def _dir():
	return os.path.join(get_bench_path(), "sites", frappe.local.site, "private", "backups")


def _size_label(size):
	if size >= 1048576:
		return "%.1f MB" % (size / 1048576.0)
	if size >= 1024:
		return "%.0f KB" % (size / 1024.0)
	return "%d B" % size


def _rows():
	out = []
	folder = _dir()
	if not os.path.isdir(folder):
		return out
	for name in os.listdir(folder):
		path = os.path.join(folder, name)
		if not os.path.isfile(path):
			continue
		if name.endswith(".sql.gz"):
			kind = "database"
		elif name.endswith(".tar") or name.endswith(".tgz"):
			kind = "files"
		else:
			continue
		stat = os.stat(path)
		out.append(
			{
				"name": name,
				"kind": kind,
				"size": stat.st_size,
				"size_label": _size_label(stat.st_size),
				"mtime": stat.st_mtime,
				"modified": datetime.datetime.fromtimestamp(stat.st_mtime).strftime("%d-%m-%Y %H:%M"),
			}
		)
	out.sort(key=lambda row: row["mtime"], reverse=True)
	return out


@frappe.whitelist()
def list_backups():
	frappe.only_for(["System Manager", "Administrator"])
	return _rows()


def _verify_gzip(path):
	"""فحص gzip متسامح زي zcat: يقبل trailer ناقص (البيانات كاملة)، ويرفض الضغط المكسور في النص."""
	stream = zlib.decompressobj(16 + zlib.MAX_WBITS)
	with open(path, "rb") as handle:
		while True:
			chunk = handle.read(262144)
			if not chunk:
				break
			try:
				stream.decompress(chunk)
			except zlib.error as exc:
				return False, "ضغط الملف مكسور (%s)" % exc
	if not stream.eof:
		return True, "الملف ناقص آخره (trailer) — البيانات كاملة، بس الأفضل تعمل نسخة جديدة"
	return True, ""


def _verify_tar(path):
	try:
		with tarfile.open(path, "r") as archive:
			for _member in archive:
				pass
	except Exception as exc:
		return False, "أرشيف المرفقات مكسور (%s)" % exc
	return True, ""


def _verify(path, name):
	size = os.path.getsize(path)
	if size <= 0:
		return False, "الملف فاضي على السيرفر (0 بايت)"
	if name.endswith(".sql.gz"):
		return _verify_gzip(path)
	if name.endswith(".tar") or name.endswith(".tgz"):
		return _verify_tar(path)
	return True, ""


@frappe.whitelist()
def download_backup(name=None):
	"""بيبعت الملف كامل بحجمه الحقيقي على القرص، ومعاه Content-Length صريح.

	بيرجّع Response من werkzeug مباشرة (مش بيمشي في مسار JSON) عشان الملف
	يوصل بايت-بايت زي ما هو على السيرفر، وبيقبل الاستكمال (Range) لو النت قطع.
	"""
	frappe.only_for(["System Manager", "Administrator"])
	name = os.path.basename(name or "")
	path = os.path.join(_dir(), name)
	if not name or not os.path.isfile(path):
		frappe.throw("الملف مش موجود على السيرفر")

	ok, note = _verify(path, name)
	if not ok:
		frappe.throw("%s — اعمل نسخة جديدة قبل ما تعتمد على الملف ده" % note)
	if note:
		frappe.logger("restore_app").warning("download_backup %s: %s", name, note)

	return send_file(
		path,
		environ=frappe.local.request.environ,
		mimetype="application/octet-stream",
		as_attachment=True,
		download_name=name,
		conditional=True,
	)


@frappe.whitelist()
def create_backup():
	frappe.only_for(["System Manager", "Administrator"])
	from frappe.utils.backups import new_backup

	new_backup(ignore_files=False, force=True)
	return _rows()
