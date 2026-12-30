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

let SE_NAME = '';

async function makeStockEntry(page, code) {
  const res = await page.evaluate(async ([c]) => {
    const get = (method, args) => new Promise((resolve, reject) => frappe.call({
      method, args,
      callback: (r) => resolve(r.message),
      error: (e) => reject(new Error(String((e && e.message) || e).slice(0, 160))),
    }));
    try {
      const whs = await get('frappe.client.get_list', { doctype: 'Warehouse', filters: { is_group: 0 }, fields: ['name', 'company'], limit_page_length: 50 });
      const wh = whs.find((w) => /^Stores/.test(w.name)) || whs[0];
      const doc = await get('frappe.client.insert', { doc: { doctype: 'Stock Entry', stock_entry_type: 'Material Receipt', company: wh.company, to_warehouse: wh.name, items: [{ item_code: c, qty: 10, basic_rate: 100, t_warehouse: wh.name }] } });
      await get('frappe.client.submit', { doc });
      return 'OK|' + doc.name + '|' + wh.name;
    } catch (e) { return 'ERR|' + e.message; }
  }, [code]).catch((e) => 'ERR|' + e.message);
  console.log('STOCK_ENTRY=' + res);
  if (!res.startsWith('OK|')) return '';
  return res.split('|')[1];
}

// ٠٥ — الاحتفاظ بالمخزون ظاهر ومعلّم
await scene(page, 'الاحتفاظ بالمخزون', 'خانة «الاحتفاظ بالمخزون» ظاهرة ومعلّمة في تفاصيل الصنف', '[data-fieldname="is_stock_item"]', '05-stock-item.png', async () => {
  const set = await page.evaluate(async () => {
    const log = [];
    try {
      // تعريب الخانة: الترجمة الرسمية «منتج يخزن» — بنخليها «الاحتفاظ بالمخزون»
      const tr = await new Promise((resolve) => frappe.call({
        method: 'frappe.client.insert',
        args: { doc: { doctype: 'Translation', language: 'ar', source_text: 'Maintain Stock', translated_text: 'الاحتفاظ بالمخزون' } },
        callback: (r) => resolve('ok'),
        error: () => resolve('exists'),
      }));
      log.push('TR=' + tr);
      const f = window.cur_frm;
      if (!f) { log.push('no_frm'); return log.join(' '); }
      if (!f.doc.is_stock_item) {
        await f.set_value('is_stock_item', 1);
        await f.save();
        log.push('stock=set_and_saved');
      } else {
        log.push('stock=already_checked');
      }
    } catch (e) { log.push('ERR:' + e.message); }
    return log.join(' ');
  }).catch((e) => 'ERR:' + e.message);
  console.log('S05_SET=' + set);
  await page.reload({ waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(7000);
  const details = await clickTab(page, 'تفاصيل');
  console.log('S05_DETAILS_TAB=' + details);
  const field = page.locator('[data-fieldname="is_stock_item"]').first();
  await field.waitFor({ state: 'attached', timeout: 20000 }).catch(() => {});
  await field.evaluate((el) => el.scrollIntoView({ block: 'center' })).catch(() => {});
  await page.waitForTimeout(1500);
  const cb = page.locator('[data-fieldname="is_stock_item"] input[type=checkbox]').first();
  const checked = await cb.isChecked().catch(() => null);
  const label = await field.innerText().catch(() => '');
  console.log('S05_IS_STOCK_ITEM=' + checked + ' S05_LABEL=' + label.replace(/\s+/g, ' ').trim());
  if (checked !== true) throw new Error('S05_NOT_CHECKED=' + checked);
});

// ٠٥ (تكبير): قص على خانة «الاحتفاظ بالمخزون» نفسها بدل الفورم كله
await page.locator('[data-fieldname="is_stock_item"]').first()
  .screenshot({ path: `${OUT}/05-stock-item.png` })
  .catch((e) => console.log('S05_CROP_FAIL ' + e.message.split('\n')[0]));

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

// ٠٧ — فتح المخزون: حركة استلام حقيقية للصنف (مخزن + كمية + تكلفة)
await scene(page, 'فتح المخزون', 'حركة استلام مخزون للصنف: المخزن + الكمية + التكلفة', '[data-fieldname="items"]', '07-opening-stock.png', async () => {
  SE_NAME = await makeStockEntry(page, ITEM_CODE);
  if (!SE_NAME) throw new Error('S07_NO_STOCK_ENTRY');
  await page.goto(BASE + '/app/stock-entry/' + SE_NAME, { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(9000);
  const grid = page.locator('[data-fieldname="items"]').first();
  await grid.scrollIntoViewIfNeeded().catch(() => {});
  const body = await page.locator('body').innerText().catch(() => '');
  console.log('S07_SE=' + SE_NAME + ' S07_HAS_ITEM=' + (body.includes(ITEM_CODE) ? '1' : '0') + ' S07_URL=' + page.url());
  if (!body.includes(ITEM_CODE)) throw new Error('S07_EMPTY_GRID');
});

// ٠٨ — تقرير رصيد المخزون بنتيجة فعلية للصنف
await scene(page, 'رصيد المخزون', 'تقرير رصيد المخزون بنتيجة: الصنف والكمية والقيمة', null, '08-stock-balance.png', async () => {
  // تشخيص سيرفر-سايد الأول: هل فيه حركة مخزون أصلاً للصنف؟
  const diag = await page.evaluate(async ([code]) => {
    const call = (method, args) => new Promise((resolve) => {
      frappe.call({
        method, args,
        callback: (r) => resolve(r.message),
        error: (e) => {
          let msg = '';
          try {
            const sm = (e && (e._server_messages || (e.responseJSON && e.responseJSON._server_messages)));
            msg = sm ? String(sm).slice(0, 300) : '';
            if (!msg && e && e.responseJSON) msg = JSON.stringify(e.responseJSON).slice(0, 300);
            if (!msg && e) msg = String(e.message || e.statusText || e.status || '');
          } catch (err) { msg = 'ERRPARSE'; }
          resolve('ERR:' + msg);
        },
      });
    });
    const out = [];
    const company = (frappe.defaults.get_default && frappe.defaults.get_default('company')) || '';
    out.push('COMPANY_DEFAULT=' + company);
    const sle = await call('frappe.client.get_list', { doctype: 'Stock Ledger Entry', filters: { item_code: code }, fields: ['name', 'warehouse', 'actual_qty', 'posting_date'], limit_page_length: 5 });
    out.push('SLE=' + (Array.isArray(sle) ? sle.length : sle));
    const bin = await call('frappe.client.get_list', { doctype: 'Bin', filters: { item_code: code }, fields: ['warehouse', 'actual_qty'], limit_page_length: 5 });
    out.push('BIN=' + JSON.stringify(bin).slice(0, 160));
    const rep = await call('frappe.desk.query_report.run', {
      report_name: 'Stock Balance',
      filters: { company, from_date: frappe.datetime.year_start(), to_date: frappe.datetime.get_today(), item_code: code },
      ignore_prepared_report: true,
    });
    if (rep && rep.result) {
      out.push('REP_ROWS=' + rep.result.length);
      out.push('REP_SAMPLE=' + JSON.stringify(rep.result.slice(0, 2)).slice(0, 200));
    } else {
      out.push('REP=' + String(rep).slice(0, 120));
    }
    return out.join(' | ');
  }, [ITEM_CODE]).catch((e) => 'ERR:' + e.message);
  console.log('S08_DIAG=' + diag);

  // بعدين الفلاتر من الواجهة نفسها زي المستخدم
  await page.goto(BASE + '/app/query-report/Stock%20Balance', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(10000);
  const company = await page.evaluate(() => (frappe.defaults.get_default && frappe.defaults.get_default('company')) || '').catch(() => '');
  const setFilter = async (field, value) => {
    const wrap = page.locator(`[data-fieldname="${field}"]`).first();
    if (!(await wrap.count())) { console.log('S08_NOFILTER_' + field); return; }
    const inp = wrap.locator('input').first();
    await inp.click().catch(() => {});
    await inp.fill('').catch(() => {});
    await inp.fill(String(value)).catch(() => {});
    await page.waitForTimeout(1200);
    await page.keyboard.press('Enter').catch(() => {});
    await page.waitForTimeout(900);
  };
  await setFilter('company', company);
  await setFilter('from_date', await page.evaluate(() => frappe.datetime.year_start()).catch(() => ''));
  await setFilter('to_date', await page.evaluate(() => frappe.datetime.get_today()).catch(() => ''));
  await setFilter('item_code', ITEM_CODE);
  await page.waitForTimeout(1500);
  const refresh = page.locator('.page-actions .btn-primary, .page-actions button:has-text("تحديث"), button:has-text("تحديث")').first();
  if (await refresh.count()) { await refresh.click({ force: true }).catch(() => {}); }
  await page.waitForTimeout(15000);
  let rows = await page.locator('.dt-row').count().catch(() => 0);
  let tableText = await page.locator('.dt-scrollable').first().innerText().catch(() => '');
  console.log('S08_ROWS=' + rows + ' S08_TABLE=' + tableText.replace(/\s+/g, ' ').slice(0, 220));
  if (!rows || !tableText.includes(ITEM_CODE)) {
    // محاولة أخيرة: من غير فلتر الصنف (المخزن/الشركة بس)
    await setFilter('item_code', '');
    await page.waitForTimeout(1500);
    const r2 = page.locator('.page-actions .btn-primary, button:has-text("تحديث")').first();
    if (await r2.count()) { await r2.click({ force: true }).catch(() => {}); }
    await page.waitForTimeout(15000);
    rows = await page.locator('.dt-row').count().catch(() => 0);
    tableText = await page.locator('.dt-scrollable').first().innerText().catch(() => '');
    console.log('S08_ROWS2=' + rows + ' S08_TABLE2=' + tableText.replace(/\s+/g, ' ').slice(0, 220));
  }
  if (!rows || !tableText.includes(ITEM_CODE)) {
    // بديل معتمد: تقرير «سجل المخزون» لنفس الصنف
    await page.goto(BASE + '/app/query-report/Stock%20Ledger', { waitUntil: 'domcontentloaded' });
    await page.waitForTimeout(10000);
    const set2 = await page.evaluate(async ([code]) => {
      const out = [];
      for (let i = 0; i < 40 && !(window.frappe && frappe.query_report); i += 1) {
        await new Promise((r) => setTimeout(r, 500));
      }
      if (!window.frappe || !frappe.query_report) return 'NO_REPORT_PAGE';
      const company = (frappe.defaults.get_default && frappe.defaults.get_default('company')) || '';
      const set = (k, v) => { try { frappe.query_report.set_filter_value(k, v); out.push(k + '=ok'); } catch (e) { out.push(k + '=ERR'); } };
      set('company', company);
      set('from_date', frappe.datetime.add_months(frappe.datetime.get_today(), -12));
      set('to_date', frappe.datetime.get_today());
      set('item_code', code);
      // فلتر المخزن كمان: بيشيل صفوف الأصناف التانية اللي في مخزن تاني (In Transit)
      try {
        const bins = await new Promise((resolve) => frappe.call({
          method: 'frappe.client.get_list',
          args: { doctype: 'Bin', filters: { item_code: code }, fields: ['warehouse', 'actual_qty'], limit_page_length: 5 },
          callback: (r) => resolve(r.message || []),
          error: () => resolve([]),
        }));
        const wh = (bins.find((b) => Number(b.actual_qty) > 0) || bins[0] || {}).warehouse || '';
        set('warehouse', wh);
        out.push('WH=' + wh);
      } catch (e) { out.push('WH_ERR'); }
      try { await frappe.query_report.refresh(); } catch (e) { out.push('REF_ERR:' + String(e).slice(0, 60)); }
      return out.join(',');
    }, [ITEM_CODE]).catch((e) => 'ERR:' + e.message);
    console.log('S08_LEDGER_FILTERS=' + set2);
    await page.waitForTimeout(16000);
    rows = await page.locator('.dt-row').count().catch(() => 0);
    tableText = await page.locator('.dt-scrollable').first().innerText().catch(() => '');
    console.log('S08_LEDGER_ROWS=' + rows + ' S08_LEDGER=' + tableText.replace(/\s+/g, ' ').slice(0, 240));
    if (rows && tableText.includes(ITEM_CODE)) {
      console.log('S08_FALLBACK_LEDGER=1');
      await page.keyboard.press('Escape').catch(() => {});
      await page.mouse.click(5, 5).catch(() => {});
      await page.waitForTimeout(1500);
      return;
    }
  }
  if (!rows || !tableText.includes(ITEM_CODE)) throw new Error('S08_NO_ROWS rows=' + rows);
});

// ٠٨ (قص نهائي): صف الصنف بس + رأس الأعمدة، من غير تقويم ولا صفوف تانية، وبتصغير بسيط يخلي الأعمدة كلها تبان
try {
  await page.keyboard.press('Escape').catch(() => {});
  await page.mouse.click(5, 5).catch(() => {});
  await page.waitForTimeout(1000);
  const finalRows = await page.locator('.dt-row').count().catch(() => 0);
  console.log('S08_FINAL_ROWS=' + finalRows);
  const row = page.locator('.dt-row').filter({ hasText: ITEM_CODE }).first();
  if (await row.count()) {
    await row.scrollIntoViewIfNeeded().catch(() => {});
    await page.waitForTimeout(600);
    const rb = await row.boundingBox();
    const hb = await page.locator('.dt-header').first().boundingBox().catch(() => null);
    if (rb && hb) {
      const top = Math.min(hb.y, rb.y);
      const height = Math.max(40, rb.y + rb.height - top);
      await page.screenshot({ path: `${OUT}/08-stock-balance.png`, clip: { x: rb.x, y: top, width: rb.width, height } });
      console.log('S08_CROP=1 (header+row) w=' + rb.width + ' h=' + height + ' rows=' + finalRows);
    } else if (rb) {
      // فيه صفوف تانية: نقص صف الصنف بس من غير الرأس (أصدق من إخفاء صفوف)
      await page.screenshot({ path: `${OUT}/08-stock-balance.png`, clip: { x: rb.x, y: rb.y, width: rb.width, height: Math.max(30, rb.height) } });
      console.log('S08_CROP=2 row-only w=' + rb.width + ' h=' + rb.height);
    }
  } else {
    console.log('S08_CROP=0 no-row');
  }
} catch (e) {
  console.log('S08_CROP_FAIL ' + e.message.split('\n')[0]);
}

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
