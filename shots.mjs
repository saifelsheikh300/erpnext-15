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

let ITEM_CODE = '';
let ITEM_NAME = 'جبنة رومي كيلو';

// ٠١ — شاشة المخزون (workspace)
await scene(page, 'شاشة المخزون', 'workspace المخزون وكارت كتالوج العناصر', '.widget, .widget-group, [data-label="كتالوج العناصر"]', '01-stock-workspace.png', async () => {
  await page.goto(BASE + '/app/stock', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(9000);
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
await scene(page, 'صنف جديد', 'الاسم والمجموعة متسجلين ورمز السلعة فاضي', '[data-fieldname="item_group"] input', '03-new-item.png', async () => {
  await page.goto(BASE + '/app/item/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(6000);
  const nm = page.locator('[data-fieldname="item_name"] input').first();
  await nm.click();
  await nm.fill(ITEM_NAME);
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
  ITEM_CODE = await page.evaluate(() => (window.cur_frm && cur_frm.doc && cur_frm.doc.name) || '').catch(() => '');
  console.log('S04_CODE_AFTER=' + code + ' S04_DOC=' + ITEM_CODE + ' S04_URL=' + page.url());
  if (!/\/app\/item\/[^/]+$/.test(page.url()) || /\/new$/.test(page.url())) {
    throw new Error('S04_NOT_SAVED ' + page.url());
  }
  if (!ITEM_CODE || /\/new$/.test(page.url())) { ITEM_CODE = page.url().split('/').pop(); }
  await page.waitForTimeout(1500);
});

// ٠٥ — الاحتفاظ بالمخزون ظاهر ومعلّم
await scene(page, 'الاحتفاظ بالمخزون', 'خانة «الاحتفاظ بالمخزون» ظاهرة ومعلّمة في تفاصيل الصنف', '[data-fieldname="is_stock_item"]', '05-stock-item.png', async () => {
  const set = await page.evaluate(async () => {
    try {
      const f = window.cur_frm;
      if (!f) return 'no_frm';
      if (!f.doc.is_stock_item) {
        await f.set_value('is_stock_item', 1);
        await f.save();
        return 'set_and_saved';
      }
      return 'already_checked';
    } catch (e) { return 'ERR:' + e.message; }
  }).catch((e) => 'ERR:' + e.message);
  console.log('S05_SET=' + set);
  await page.waitForTimeout(2500);
  const details = await clickTab(page, 'تفاصيل');
  console.log('S05_DETAILS_TAB=' + details);
  const field = page.locator('[data-fieldname="is_stock_item"]').first();
  await field.waitFor({ state: 'attached', timeout: 20000 }).catch(() => {});
  await field.evaluate((el) => el.scrollIntoView({ block: 'center' })).catch(() => {});
  await page.waitForTimeout(1500);
  const cb = page.locator('[data-fieldname="is_stock_item"] input[type=checkbox]').first();
  const checked = await cb.isChecked().catch(() => null);
  const label = await page.locator('label[for="is_stock_item"], [data-fieldname="is_stock_item"] .control-label').first().innerText().catch(() => '');
  console.log('S05_IS_STOCK_ITEM=' + checked + ' S05_LABEL=' + label.trim());
  if (checked !== true) throw new Error('S05_NOT_CHECKED=' + checked);
});

// ٠٦ — الأسعار: سعر الشراء وسعر البيع للصنف نفسه
await scene(page, 'الأسعار', 'سعر الشراء وسعر البيع للصنف بأرقام حقيقية', null, '06-prices.png', async () => {
  const res = await page.evaluate(async ([code]) => {
    const out = [];
    const call = (method, args) => new Promise((resolve) => {
      frappe.call({ method, args, callback: (r) => resolve('ok:' + (r.message && r.message.name ? r.message.name : '')), error: (e) => resolve('err:' + String((e && e.message) || e).slice(0, 90)) });
    });
    out.push('PL_BUY=' + await call('frappe.client.insert', { doc: { doctype: 'Price List', price_list_name: 'سعر الشراء', currency: 'EGP', buying: 1, selling: 1, enabled: 1 } }));
    out.push('PL_SELL=' + await call('frappe.client.insert', { doc: { doctype: 'Price List', price_list_name: 'سعر البيع', currency: 'EGP', buying: 1, selling: 1, enabled: 1 } }));
    out.push('IP_BUY=' + await call('frappe.client.insert', { doc: { doctype: 'Item Price', item_code: code, price_list: 'سعر الشراء', price_list_rate: 100, currency: 'EGP' } }));
    out.push('IP_SELL=' + await call('frappe.client.insert', { doc: { doctype: 'Item Price', item_code: code, price_list: 'سعر البيع', price_list_rate: 130, currency: 'EGP' } }));
    return out.join(' | ');
  }, [ITEM_CODE]).catch((e) => 'ERR:' + e.message);
  console.log('S06_PRICES=' + res);
  await page.evaluate((code) => frappe.set_route('List', 'Item Price', { item_code: code }), ITEM_CODE);
  await page.waitForTimeout(10000);
  const body = await page.locator('body').innerText().catch(() => '');
  console.log('S06_HAS_CODE=' + (body.includes(ITEM_CODE) ? '1' : '0') + ' S06_HAS_BUY=' + (/100/.test(body) ? '1' : '0') + ' S06_HAS_SELL=' + (/130/.test(body) ? '1' : '0'));
  if (!body.includes(ITEM_CODE)) throw new Error('S06_NO_ROWS');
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
  const itemInp = page.locator('[data-fieldname="items"] [data-fieldname="item_code"] input').first();
  await itemInp.click({ force: true }).catch(() => {});
  await itemInp.fill(ITEM_CODE || 'جبنة رومي');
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

// ٠٨ — تقرير رصيد المخزون بنتيجة فعلية للصنف
await scene(page, 'رصيد المخزون', 'تقرير رصيد المخزون بنتيجة: الصنف والكمية والقيمة', null, '08-stock-balance.png', async () => {
  const prep = await page.evaluate(async ([code]) => {
    const log = [];
    const get = (method, args) => new Promise((resolve, reject) => frappe.call({ method, args, callback: (r) => resolve(r.message), error: (e) => reject(new Error(String((e && e.message) || e).slice(0, 160))) }));
    try {
      const whs = await get('frappe.client.get_list', { doctype: 'Warehouse', filters: { is_group: 0 }, fields: ['name', 'company'], limit_page_length: 1 });
      const wh = whs[0].name;
      const company = whs[0].company;
      log.push('WH=' + wh);
      const doc = await get('frappe.client.insert', { doc: { doctype: 'Stock Entry', stock_entry_type: 'Material Receipt', company, to_warehouse: wh, items: [{ item_code: code, qty: 10, basic_rate: 100, t_warehouse: wh }] } });
      log.push('SE=' + doc.name);
      await get('frappe.client.submit', { doc });
      log.push('SUBMITTED');
    } catch (e) { log.push('ERR=' + e.message); }
    return log.join(' ');
  }, [ITEM_CODE]).catch((e) => 'ERR:' + e.message);
  console.log('S08_PREP=' + prep);

  await page.goto(BASE + '/app/query-report/Stock Balance', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(9000);
  const set = await page.evaluate(async ([code]) => {
    try {
      const qr = frappe.query_report;
      const put = (k, v) => {
        if (typeof qr.set_filter_value === 'function') { qr.set_filter_value(k, v); return; }
        const f = qr.get_filter && qr.get_filter(k);
        if (f && typeof f.set_value === 'function') f.set_value(v);
      };
      put('company', frappe.defaults.get_default('company'));
      put('from_date', frappe.datetime.year_start());
      put('to_date', frappe.datetime.get_today());
      put('item_code', code);
      await qr.refresh();
      return 'refreshed';
    } catch (e) { return 'ERR:' + e.message; }
  }, [ITEM_CODE]).catch((e) => 'ERR:' + e.message);
  console.log('S08_FILTERS=' + set);
  await page.waitForTimeout(8000);
  const body = await page.locator('body').innerText().catch(() => '');
  console.log('S08_HAS_ROWS=' + (body.includes(ITEM_CODE) ? '1' : '0'));
  if (!body.includes(ITEM_CODE)) throw new Error('S08_NO_ROWS');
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

const files = fs.readdirSync(OUT).filter((f) => f.endsWith('.png')).sort();
const hashes = new Set(files.map((f) => crypto.createHash('sha256').update(fs.readFileSync(`${OUT}/${f}`)).digest('hex')));
console.log('SHOT_FILES=' + files.length + ' UNIQUE=' + hashes.size + ' ITEM_CODE=' + ITEM_CODE);
if (failures.length) { console.log('FAILED_SCENES=' + failures.length); process.exit(4); }
if (hashes.size !== files.length) { console.log('DUPLICATE_IMAGES'); process.exit(5); }
if (files.length < 8) { console.log('TOO_FEW_IMAGES=' + files.length); process.exit(6); }
console.log('SHOTS_OK ' + files.length);
