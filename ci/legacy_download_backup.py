# -*- coding: utf-8 -*-
"""نسخة «قبل الإصلاح» من دالة التحميل — بتتحط في التطبيق وقت الاختبار بس
عشان CI يثبت العيب الأصلي (ملف ناقص) جنب النسخة المصلَّحة.

النسخة دي هي نفسها اللي كانت بتتولد في customizations/install_flow.sh.
"""

import datetime
import os

import frappe
from frappe.utils import get_bench_path


def _dir():
	return os.path.join(get_bench_path(), "sites", frappe.local.site, "private", "backups")


def _size_label(size):
	if size >= 1048576:
		return "%.1f MB" % (size / 1048576.0)
	if size >= 1024:
		return "%.0f KB" % (size / 1024.0)
	return "%d B" % size


@frappe.whitelist()
def list_backups():
	frappe.only_for(["System Manager", "Administrator"])
	out = []
	folder = _dir()
	if not os.path.isdir(folder):
		return out
	for name in os.listdir(folder):
		path = os.path.join(folder, name)
		if not os.path.isfile(path):
			continue
		if not (name.endswith(".sql.gz") or name.endswith(".tar") or name.endswith(".tgz")):
			continue
		stat = os.stat(path)
		out.append(
			{
				"name": name,
				"size": stat.st_size,
				"size_label": _size_label(stat.st_size),
				"modified": datetime.datetime.fromtimestamp(stat.st_mtime).strftime("%d-%m-%Y %H:%M"),
			}
		)
	out.sort(key=lambda row: row["modified"], reverse=True)
	return out


@frappe.whitelist()
def download_backup(name=None):
	frappe.only_for(["System Manager", "Administrator"])
	name = os.path.basename(name or "")
	path = os.path.join(_dir(), name)
	if not name or not os.path.isfile(path):
		frappe.throw("الملف مش موجود على السيرفر")
	with open(path, "rb") as handle:
		content = handle.read()
	frappe.local.response.filename = name
	frappe.local.response.filecontent = content
	frappe.local.response.type = "download"
