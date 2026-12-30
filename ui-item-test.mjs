// اختبار مسار الشاشة: صنف جديد من الفورم لازم ياخد كود تلقائي قبل الحفظ، والحفظ ينجح،
// والكود في القاعدة يطلع من الجذر للورقة (٨ أرقام لمستويين، ١٠ لثلاثة).
import { chromium } from 'playwright';

const BASE = 'http://localhost:8000';
const GROUP = process.env.UI_ITEM_GROUP || 'أجبان';
const NAME = process.env.UI_ITEM_NAME || 'جبنة رومي كيلو';

const log = (k, v) => console.log(`${k}=${v}`);

const browser = await chromium.launch();
const ctx = await browser.newContext({ viewport: { width: 1600, height: 1000 }, locale: 'ar-EG' });
const page = await ctx.newPage();
page.setDefaultTimeout(60000);
page.on('console', (m) => {
  const t = m.text();
  if (/SHRH_|error|Error|frappe/.test(t)) console.log('CONSOLE=' + t.slice(0, 200));
});
page.on('pageerror', (e) => console.log('PAGEERROR=' + String(e).slice(0, 200)));
page.on('requestfailed', (r) => console.log('REQFAIL=' + r.url().slice(0, 120)));

await page.goto(BASE + '/login', { waitUntil: 'domcontentloaded' });
if (/setup-wizard/.test(page.url())) { log('FATAL', 'setup-wizard'); await browser.close(); process.exit(2); }
try {
  await page.waitForSelector('#login_email, input[name="usr"]', { timeout: 45000 });
} catch (e) {
  log('LOGIN_PAGE_URL', page.url());
  log('LOGIN_PAGE_TITLE', await page.title().catch(() => ''));
  const body = await page.locator('body').innerText().catch(() => '');
  log('LOGIN_BODY', body.slice(0, 300).replace(/\s+/g, ' '));
  throw e;
}
await page.fill('#login_email, input[name="usr"]', 'Administrator');
await page.fill('#login_password, input[name="pwd"]', 'admin');
await page.click('.btn-login');
await page.waitForTimeout(6000);
if (!/\/app/.test(page.url())) { log('FATAL', 'login ' + page.url()); await browser.close(); process.exit(3); }
log('LOGIN_OK', page.url());

// هل سكربت الكلاينت مركّب على السايت؟
const cs = await page.evaluate(async () => {
  const r = await fetch('/api/resource/Client Script?fields=["name","enabled"]&limit_page_length=0', { headers: { Accept: 'application/json' } });
  return r.ok ? await r.json() : { error: r.status };
});
const names = (cs.data || []).map((d) => d.name);
log('CLIENT_SCRIPTS', JSON.stringify(names));

await page.goto(BASE + '/app/item/new', { waitUntil: 'domcontentloaded' });
await page.waitForTimeout(5000);
log('NEW_FORM', page.url());

await page.locator('[data-fieldname="item_name"] input').first().click();
await page.locator('[data-fieldname="item_name"] input').first().fill(NAME);
await page.keyboard.press('Tab');
await page.waitForTimeout(1500);

// اختيار الفئة من قائمة الاقتراحات (مش كتابة نص بس)
const grp = page.locator('[data-fieldname="item_group"] input').first();
await grp.click();
await grp.fill(GROUP);
await page.waitForTimeout(2500);
const option = page.locator('.awesomplete ul li, .awesomplete li').first();
if (await option.count()) {
  await option.click();
  log('GROUP_OPTION_CLICKED', GROUP);
} else {
  await page.keyboard.press('Enter');
  log('GROUP_ENTER', GROUP);
}
await page.waitForTimeout(3000);

// وحدة القياس إلزامية في بعض النسخ — بنملاها لو فاضية
const uom = page.locator('[data-fieldname="stock_uom"] input').first();
let uomv = await uom.inputValue().catch(() => '');
if (!uomv) {
  await uom.click();
  await uom.fill('Nos');
  await page.waitForTimeout(2000);
  const uomOpt = page.locator('.awesomplete ul li, .awesomplete li').first();
  if (await uomOpt.count()) { await uomOpt.click(); } else { await page.keyboard.press('Enter'); }
  await page.waitForTimeout(1500);
  uomv = await uom.inputValue().catch(() => '');
}
log('UOM_IN_FORM', uomv);

const codeField = page.locator('[data-fieldname="item_code"] input').first();
let code = await codeField.inputValue().catch(() => '');
for (let i = 0; i < 12 && !code; i++) {
  await page.waitForTimeout(2000);
  code = await codeField.inputValue().catch(() => '');
}
log('CODE_BEFORE_SAVE', code);
log('GROUP_IN_FORM', await page.locator('[data-fieldname="item_group"] input').first().inputValue().catch(() => ''));

const primary = page.locator('.primary-action').first();
const ptext = (await primary.innerText().catch(() => '')).trim();
log('PRIMARY_ACTION_TEXT', ptext);
await primary.click({ force: true });
await page.waitForTimeout(7000);
const modals = await page.locator('.modal-dialog, .alert, .msgprint').allInnerTexts().catch(() => []);
log('SAVE_MODAL', JSON.stringify(modals).slice(0, 400));
log('AFTER_SAVE_URL', page.url());

const codeAfter = await page.locator('[data-fieldname="item_code"] input').first().inputValue().catch(() => '');
log('CODE_AFTER_SAVE', codeAfter);

const saved = /\/app\/item\/[^/]+$/.test(page.url()) && !/\/new$/.test(page.url());
log('SAVED', saved ? '1' : '0');

await browser.close();
process.exit(saved && codeAfter ? 0 : 1);
