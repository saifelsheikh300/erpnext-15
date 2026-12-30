import { chromium } from 'playwright';
import fs from 'fs';
import crypto from 'crypto';

const BASE = 'http://localhost:8000';
const RUN_ID = process.env.RUN_ID || 'local';
const OUT = `demo-shots/${RUN_ID}`;
fs.mkdirSync(OUT, { recursive: true });

const notes = [];
const failures = [];
let n = 0;

async function shot(page, title, desc, expectSel, fixedName) {
  if (expectSel) {
    try {
      await page.waitForSelector(expectSel, { timeout: 30000 });
    } catch (e) {
      failures.push(`${title}: العنصر المتوقع (${expectSel}) مش موجود — ${page.url()}`);
      console.log('SHOT_FAIL ' + title + ' missing ' + expectSel + ' at ' + page.url());
    }
  }
  n += 1;
  const name = fixedName || (String(n).padStart(2, '0') + '.png');
  await page.waitForTimeout(1200);
  await page.screenshot({ path: `${OUT}/${name}` });
  notes.push(`${name} | ${title} | ${desc}`);
  console.log('SHOT ' + name + ' ' + title + ' :: ' + page.url());
}

async function scene(page, title, desc, expectSel, fixedName, fn) {
  try {
    await fn();
  } catch (e) {
    failures.push(`${title}: ${e.message.split('\n')[0]}`);
    console.log('SCENE_FAIL ' + title + ' :: ' + e.message.split('\n')[0] + ' :: ' + page.url());
  }
  await shot(page, title, desc, expectSel, fixedName);
}

const browser = await chromium.launch();
const ctx = await browser.newContext({ viewport: { width: 1920, height: 1080 }, locale: 'ar-EG' });
const page = await ctx.newPage();
page.setDefaultTimeout(60000);

await page.goto(BASE + '/login', { waitUntil: 'domcontentloaded' });
if (/setup-wizard/.test(page.url())) {
  console.log('FATAL_SETUP_WIZARD ' + page.url());
  await browser.close();
  process.exit(2);
}
await page.waitForSelector('#login_email', { timeout: 60000 });
await page.fill('#login_email', 'Administrator');
await page.fill('#login_password', 'admin');
await page.click('.btn-login');
await page.waitForTimeout(6000);
if (!/\/app/.test(page.url()) || /setup-wizard/.test(page.url())) {
  console.log('FATAL_LOGIN ' + page.url());
  await browser.close();
  process.exit(3);
}
await page.waitForSelector('.navbar, .app-logo, .desk-sidebar', { timeout: 60000 });
console.log('LOGIN_OK ' + page.url());


// أدوات مساعدة
async function clickTab(page, label) {
  const tab = page.locator(`.form-tabs .nav-link:has-text("${label}")`).first();
  if (await tab.count()) { await tab.click(); await page.waitForTimeout(1500); return true; }
  return false;
}
async function fillLink(page, field, value) {
  const inp = page.locator(`[data-fieldname="${field}"] input`).first();
  await inp.click();
  await inp.fill(value);
  await page.waitForTimeout(2200);
  const opt = page.locator('.awesomplete ul li, .awesomplete li').first();
  if (await opt.count()) { await opt.click(); } else { await page.keyboard.press('Enter'); }
  await page.waitForTimeout(1500);
  return inp.inputValue().catch(() => '');
}

// ٠١ — شاشة المخزون (workspace)
await scene(page, 'شاشة المخزون', 'workspace المخزون وكارت كتالوج العناصر', '.widget, .widget-group, [data-label="كتالوج العناصر"]', '01-stock-workspace.png', async () => {
  await page.goto(BASE + '/app/stock', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(9000);
  // ننزل لكارت «كتالوج العناصر» بدل بلوك الإعداد الإنجليزي
  const card = page.locator('text=كتالوج العناصر').first();
  if (await card.count()) {
    await card.scrollIntoViewIfNeeded().catch(() => {});
    await page.waitForTimeout(1500);
  } else {
    await page.mouse.wheel(0, 700);
    await page.waitForTimeout(1500);
  }
  console.log('S01_URL=' + page.url());
});

// ٠٢ — قائمة السلعة + زر إضافة صنف
await scene(page, 'قائمة السلعة', 'قائمة الأصناف وزر إضافة صنف', '.list-row, .grid-row', '02-item-list.png', async () => {
  await page.goto(BASE + '/app/item', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(8000);
  console.log('S02_URL=' + page.url());
});

// ٠٣ — فورم صنف جديد: الاسم + المجموعة + رمز السلعة فاضي
let NEW_NAME = 'جبنة رومي كيلو';
await scene(page, 'صنف جديد', 'الاسم والمجموعة متسجلين ورمز السلعة فاضي', '[data-fieldname="item_group"] input', '03-new-item.png', async () => {
  await page.goto(BASE + '/app/item/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(6000);
  const nm = page.locator('[data-fieldname="item_name"] input').first();
  await nm.click();
  NEW_NAME = 'جبنة رومي كيلو ' + Date.now().toString().slice(-4);
  await nm.fill(NEW_NAME);
  await page.keyboard.press('Tab');
  await page.waitForTimeout(1200);
  const g = await fillLink(page, 'item_group', 'أجبان');
  console.log('S03_GROUP=' + g);
  let uom = await fillLink(page, 'stock_uom', 'عدد');
  if (!uom || uom === '') { uom = await fillLink(page, 'stock_uom', 'Nos'); }
  console.log('S03_UOM=' + uom);
  const code = await page.locator('[data-fieldname="item_code"] input').first().inputValue().catch(() => '(no-field)');
  console.log('S03_CODE_BEFORE=' + code);
  await page.waitForTimeout(1200);
});

// ٠٤ — بعد الحفظ: رمز السلعة مولّد
await scene(page, 'بعد الحفظ', 'نفس الفورم ورمز السلعة اتولد', null, '04-after-save.png', async () => {
  await page.locator('.primary-action').first().click({ force: true });
  await page.waitForTimeout(9000);
  const modals = await page.locator('.modal-dialog, .alert, .msgprint').allInnerTexts().catch(() => []);
  if (modals.length) { console.log('S04_MODAL=' + JSON.stringify(modals).slice(0, 300)); }
  const code = await page.locator('[data-fieldname="item_code"] input').first().inputValue().catch(() => '(no-field)');
  console.log('S04_CODE_AFTER=' + code + ' S04_URL=' + page.url());
  if (!/\/app\/item\/[^/]+$/.test(page.url()) || /\/new$/.test(page.url())) {
    throw new Error('S04_NOT_SAVED ' + page.url());
  }
  await page.waitForTimeout(1500);
});

// ٠٥ — الاحتفاظ بالمخزون معلّم
await scene(page, 'الاحتفاظ بالمخزون', 'خانة الاحتفاظ بالمخزون معلّمة', '[data-fieldname="is_stock_item"]', '05-stock-item.png', async () => {
  await clickTab(page, 'تفاصيل');
  await page.waitForTimeout(1000);
  const cb = page.locator('[data-fieldname="is_stock_item"] input[type=checkbox]').first();
  const checked = await cb.isChecked().catch(() => null);
  console.log('S05_IS_STOCK_ITEM=' + checked);
  await page.waitForTimeout(800);
});

// ٠٦ — الأسعار: شراء وبيع
await scene(page, 'الأسعار', 'سعر الشراء وسعر البيع', null, '06-prices.png', async () => {
  const opened = await clickTab(page, 'مبيعات');
  console.log('S06_SELL_TAB=' + opened);
  await page.waitForTimeout(1500);
});

// ٠٧ — فتح المخزون: المخزن + الصنف + الكمية + التكلفة
await scene(page, 'فتح المخزون', 'مخزن + صنف + كمية + سعر التكلفة', '[data-fieldname="items"]', '07-opening-stock.png', async () => {
  await page.goto(BASE + '/app/stock-entry/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(9000);
  await fillLink(page, 'stock_entry_type', 'Material Receipt');
  await fillLink(page, 'to_warehouse', 'Stores - SEIF');
  await page.waitForTimeout(1500);
  const grid = page.locator('[data-fieldname="items"]').first();
  await grid.scrollIntoViewIfNeeded().catch(() => {});
  // الصف الأول موجود افتراضيًا — بنملا فيه مباشرة
  const itemInp = page.locator('[data-fieldname="items"] [data-fieldname="item_code"] input').first();
  await itemInp.click({ force: true }).catch(() => {});
  await itemInp.fill('جبنة رومي');
  await page.waitForTimeout(2500);
  const opt = page.locator('.awesomplete ul li, .awesomplete li').first();
  if (await opt.count()) { await opt.click(); } else { await page.keyboard.press('Enter'); }
  await page.waitForTimeout(3000);
  const qty = page.locator('[data-fieldname="items"] [data-fieldname="qty"] input').first();
  await qty.click({ force: true }).catch(() => {});
  await qty.fill('10');
  await page.keyboard.press('Tab');
  await page.waitForTimeout(1200);
  const rate = page.locator('[data-fieldname="items"] [data-fieldname="basic_rate"] input').first();
  await rate.click({ force: true }).catch(() => {});
  await rate.fill('100');
  await page.keyboard.press('Tab');
  await page.waitForTimeout(2500);
  const wh = await page.locator('[data-fieldname="to_warehouse"] input').first().inputValue().catch(() => '');
  const it = await itemInp.inputValue().catch(() => '');
  const q = await qty.inputValue().catch(() => '');
  console.log('S07_WH=' + wh + ' S07_ITEM=' + it + ' S07_QTY=' + q);
});

await scene(page, 'رصيد المخزون', 'تقرير رصيد المخزون بالصنف والكمية والقيمة', null, '08-stock-balance.png', async () => {
  await page.goto(BASE + '/app/query-report/Stock Balance', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(9000);
  const body = await page.locator('body').innerText().catch(() => '');
  console.log('S08_HAS_ROWS=' + (/جبنة|0101/.test(body) ? '1' : '0'));
});

// ٠٩ — لقطة القفل: قائمة الأصناف بالكود الجديد
await scene(page, 'الأصناف بالكود الجديد', 'قائمة الأصناف وفيها الصنف الجديد بكوده', '.list-row, .grid-row', '09-items-with-code.png', async () => {
  await page.goto(BASE + '/app/item', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(8000);
});

fs.writeFileSync(`${OUT}/shots.md`,
  `# لقطات الشاشة (تشغيل ${RUN_ID})\n\nالملف | المشهد | الوصف\n--- | --- | ---\n` + notes.join('\n') +
  (failures.length ? '\n\n## مشاكل\n' + failures.map((e) => '- ' + e).join('\n') : '') + '\n');

await browser.close();

if (failures.length) { console.log('FAILED_SCENES=' + failures.length); process.exit(4); }
if (uniq.size !== files.length) { console.log('DUPLICATE_IMAGES'); process.exit(5); }
if (files.length < 8) { console.log('TOO_FEW_IMAGES=' + files.length); process.exit(6); }
console.log('SHOTS_OK ' + files.length);
