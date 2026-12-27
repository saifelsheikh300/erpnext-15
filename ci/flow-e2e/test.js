const { chromium } = require("playwright");
const BASE = process.env.BASE;
const results = [];

(async () => {
	require("fs").mkdirSync("shots", { recursive: true });
	const browser = await chromium.launch();
	const ctx = await browser.newContext({ locale: "ar-EG", viewport: { width: 1280, height: 900 } });
	const login = await ctx.request.post(`${BASE}/api/method/login`, { form: { usr: "Administrator", pwd: process.env.ADMIN } });
	if (!login.ok()) throw new Error("login failed " + login.status());

	const sock = await ctx.request.get(`${BASE}/socket.io/?EIO=4&transport=polling`);
	results.push(["socket.io through proxy", sock.status() === 200]);

	const flowPage = async () => {
		const page = await ctx.newPage();
		await page.goto(`${BASE}/flow`, { waitUntil: "networkidle" });
		return page;
	};
	const send = async (page, text) => {
		const box = page.locator('textarea, [contenteditable="true"]').last();
		await box.fill(text);
		await box.press("Enter");
	};
	const check = async (name, fn) => {
		const page = await flowPage();
		let ok = true;
		try {
			await fn(page);
			const navs = await page.evaluate(() => performance.getEntriesByType("navigation").length);
			if (navs !== 1) throw new Error("navigations=" + navs);
		} catch (e) {
			ok = false;
			console.log(name, "->", e.message.split("\n")[0]);
		}
		await page.screenshot({ path: `shots/${results.length}-${ok ? "pass" : "FAIL"}.png`, fullPage: true });
		results.push([name, ok]);
		await page.close();
	};
	const see = (page, text, timeout = 30000) => page.getByText(text).first().waitFor({ timeout });
	const api = (method, data) => ctx.request.post(`${BASE}/api/method/${method}`, { data, headers: { "X-Frappe-CSRF-Token": token } });
	const p0 = await flowPage();
	const token = await p0.evaluate(() => window.csrf_token);
	await p0.close();

	await check("live reply creates the item", async (page) => {
		await send(page, "اعمل صنف اسمه كوب سيراميك، مجموعة Products، فئة فرعية Ceramics");
		await see(page, /\b\d{8}\b/);
	});

	await check("approval card in Arabic, cancel works", async (page) => {
		await page.route("**/*create_session*", (route) =>
			route.continue({ postData: JSON.stringify({ ...route.request().postDataJSON(), approval_mode: "Ask" }) }));
		await send(page, "اعمل صنف اسمه طبق سيراميك، مجموعة Products، فئة فرعية Ceramics");
		await page.getByRole("button", { name: "موافقة" }).waitFor({ timeout: 30000 });
		await page.screenshot({ path: "shots/approval-card.png" });
		await page.getByRole("button", { name: "إلغاء" }).click();
		await see(page, /رفضت|مرفوض/);
	});

	const model = async (field, value) => {
		const list = await (await ctx.request.get(`${BASE}/api/resource/Flow%20Model`)).json();
		for (const m of list.data) {
			const r = await api("frappe.client.set_value", { doctype: "Flow Model", name: m.name, fieldname: field, value });
			if (!r.ok()) throw new Error("set_value " + r.status());
		}
	};
	await check("Arabic truncation warning", async (page) => {
		await model("extra_params", JSON.stringify({ max_tokens: 40 }));
		await send(page, "اكتبلي شرح طويل جدًا ومفصل عن إدارة المخازن، على الأقل ألف كلمة، من غير أي أدوات.");
		await see(page, "الرد اتقطع", 45000);
	});

	await check("failed run shows Arabic error", async (page) => {
		await model("extra_params", "");
		await model("model_id", "no-such-model-e2e");
		await send(page, "أهلا");
		await see(page, /الطلب فشل|رفض المفتاح|الموديل مشغول/, 90000);
		await page.getByRole("button", { name: "إيقاف" }).waitFor({ state: "hidden", timeout: 10000 });
	});

	await browser.close();
	console.log("\n| check | result |\n|---|---|");
	for (const [name, ok] of results) console.log(`| ${name} | ${ok ? "PASS" : "FAIL"} |`);
	process.exit(results.every(([, ok]) => ok) ? 0 : 1);
})().catch((e) => {
	console.log(e.message);
	process.exit(1);
});
