#!/usr/bin/env python3
# تشغيل تاني 2026-12-30: نفس الاختبار، بس الـworkflow بقى بيثبّت التطبيق زي restore-safety
# -*- coding: utf-8 -*-
"""إثبات إن تحميل النسخة الاحتياطية بيرجّع نفس الملف بالظبط.

بيتنزّل كل ملف من تلات مسارات ويقارن مع الملف اللي على القرص:
  legacy = restore_app.api_legacy.download_backup  (الكود القديم — المتوقع يفشل)
  fixed  = restore_app.api.download_backup         (الكود الجديد — لازم ينجح)
  native = /backups/<name>                         (مسار frappe الأصلي — لازم ينجح)

المقارنة: الحجم + sha256. وأي مسار من fixed/native فشل ⇒ exit 1.
"""

import argparse
import hashlib
import http.cookiejar
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

ENDPOINTS = (
	("legacy", "/api/method/restore_app.api_legacy.download_backup?name=", False),
	("fixed", "/api/method/restore_app.api.download_backup?name=", True),
	("native", "/backups/", True),
)


def sha256_file(path):
	digest = hashlib.sha256()
	with open(path, "rb") as handle:
		for chunk in iter(lambda: handle.read(1024 * 1024), b""):
			digest.update(chunk)
	return digest.hexdigest()


def build_opener(base):
	jar = http.cookiejar.CookieJar()
	opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
	payload = urllib.parse.urlencode({"usr": "Administrator", "pwd": "admin"}).encode()
	request = urllib.request.Request(base + "/api/method/login", data=payload, method="POST")
	with opener.open(request, timeout=120) as response:
		body = response.read().decode("utf-8", "replace")
	if "Logged In" not in body:
		print("LOGIN_FAIL: " + body[:400])
		raise SystemExit(3)
	return opener


def fetch(opener, url, target):
	request = urllib.request.Request(url, headers={"Accept": "*/*"})
	try:
		with opener.open(request, timeout=600) as response:
			status = response.status
			headers = dict(response.headers.items())
			payload = response.read()
			final_url = response.geturl()
	except urllib.error.HTTPError as exc:
		status = exc.code
		headers = dict(exc.headers.items()) if exc.headers else {}
		payload = exc.read() if hasattr(exc, "read") else b""
		final_url = url
	with open(target, "wb") as handle:
		handle.write(payload)
	return {
		"status": status,
		"content_type": headers.get("Content-Type", ""),
		"content_length": headers.get("Content-Length", ""),
		"bytes": len(payload),
		"final_url": final_url,
		"head": payload[:120],
	}


def main():
	parser = argparse.ArgumentParser()
	parser.add_argument("--base", required=True)
	parser.add_argument("--disk", required=True)
	parser.add_argument("--out", required=True)
	parser.add_argument("--label", default="dev")
	parser.add_argument("--mode", default="assert", choices=("assert", "report"))
	args = parser.parse_args()

	names = sorted(
		name
		for name in os.listdir(args.disk)
		if os.path.isfile(os.path.join(args.disk, name))
		and (name.endswith(".sql.gz") or name.endswith(".tar") or name.endswith(".tgz"))
	)
	if len(names) < 3:
		print("FILES_ON_DISK=%d (المتوقع ٣ على الأقل: database + files + private-files)" % len(names))
		return 4

	os.makedirs(args.out, exist_ok=True)
	opener = build_opener(args.base)

	failures = []
	lines = []
	lines.append("### تحميل النسخ — %s" % args.label)
	lines.append("")
	lines.append("| الملف | المسار | HTTP | Content-Length | بايت | الحجم زي القرص | sha256 زي القرص |")
	lines.append("|---|---|---|---|---|---|---|")

	for name in names:
		source = os.path.join(args.disk, name)
		source_size = os.path.getsize(source)
		source_hash = sha256_file(source)
		for label, prefix, must_pass in ENDPOINTS:
			quoted = urllib.parse.quote(name)
			url = args.base + prefix + quoted
			target = os.path.join(args.out, "%s__%s" % (label, name))
			try:
				info = fetch(opener, url, target)
			except Exception as exc:  # noqa: BLE001
				info = {"status": "ERR", "content_type": str(exc)[:80], "content_length": "",
					"bytes": 0, "final_url": url, "head": b""}
			got_hash = sha256_file(target)
			size_ok = info["bytes"] == source_size
			hash_ok = got_hash == source_hash
			lines.append(
				"| %s | %s | %s | %s | %d | %s | %s |"
				% (
					name,
					label,
					info["status"],
					info["content_length"] or "-",
					info["bytes"],
					"✅" if size_ok else "❌ (%d)" % source_size,
					"✅" if hash_ok else "❌",
				)
			)
			print(
				"[%s] %s -> status=%s ct=%s cl=%s bytes=%d/%d size_ok=%s hash_ok=%s"
				% (label, name, info["status"], info["content_type"], info["content_length"] or "-",
					info["bytes"], source_size, size_ok, hash_ok)
			)
			if not hash_ok and info["bytes"] < 20000:
				snippet = info["head"].decode("utf-8", "replace").replace("\n", " ")[:160]
				print("      head: " + snippet)
				lines.append("")
				lines.append("`%s / %s` رجّع %d بايت — أول المحتوى: `%s`" % (label, name, info["bytes"], snippet))
			if must_pass and not (size_ok and hash_ok):
				failures.append("%s/%s" % (label, name))

	print("")
	print("\n".join(lines))
	if failures:
		print("FAILURES: " + ", ".join(failures))
		if args.mode == "assert":
			return 1
	return 0


if __name__ == "__main__":
	sys.exit(main())
