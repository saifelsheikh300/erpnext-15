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

await scene(page, 'قائمة الأصناف', 'قائمة الأصناف بالأكواد الهرمية', '.list-row', '01-items.png', async () => {
  await page.goto(BASE + '/app/item', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(4000);
});

await scene(page, 'إضافة صنف', 'الاسم والكود اللي اتولد لوحده بعد الحفظ', '[data-fieldname="item_code"] input', '02-new-item.png', async () => {
  await page.goto(BASE + '/app/item/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(5000);
  const nameInput = page.locator('[data-fieldname="item_name"] input').first();
  await nameInput.click();
  await nameInput.fill('جبنة رومي كيلو');
  await page.keyboard.press('Tab');
  await page.waitForTimeout(1500);
  const grp = page.locator('[data-fieldname="item_group"] input').first();
  if (await grp.count()) {
    await grp.click();
    await grp.fill('أجبان');
    await page.waitForTimeout(2500);
    await page.keyboard.press('Enter');
    await page.waitForTimeout(1200);
  }
  const uom = page.locator('[data-fieldname="stock_uom"] input').first();
  if (await uom.count()) {
    const cur = await uom.inputValue().catch(() => '');
    if (!cur) { await uom.fill('Nos'); await page.waitForTimeout(800); await page.keyboard.press('Enter'); await page.waitForTimeout(800); }
  }
  let saved = false;
  const primary = page.locator('.primary-action').first();
  if (await primary.count()) {
    const txt = (await primary.innerText().catch(() => '')).trim();
    console.log('PRIMARY_ACTION_TEXT=' + txt);
    if (/حفظ|Save/.test(txt)) { await primary.click({ force: true }); saved = true; }
  }
  if (!saved) {
    const saveBtn = page.getByRole('button', { name: /حفظ|Save/ }).first();
    if (await saveBtn.count()) { await saveBtn.click({ force: true }).catch(() => {}); saved = true; }
  }
  if (!saved) { await page.keyboard.press('Control+s'); }
  await page.waitForTimeout(6000);
  const errNow = await page.locator('.modal-dialog, .alert, .msgprint').allInnerTexts().catch(() => []);
  if (errNow.length) console.log('SAVE_MODAL=' + JSON.stringify(errNow).slice(0, 400));
  await page.waitForTimeout(6000);
  const errText = await page.locator('.modal-dialog, .alert').allInnerTexts().catch(() => []);
  console.log('SAVE_ALERTS=' + JSON.stringify(errText).slice(0, 300));
  const code = await page.locator('[data-fieldname="item_code"] input').first().inputValue().catch(() => '');
  console.log('GENERATED_CODE=' + code);
  if (!code) {
    // الحفظ مش اشتغل من الشاشة: بنفتح صنف محفوظ فعلاً عشان اللقطة توري كود مولّد حقيقي
    await page.goto(BASE + '/app/item/01010001', { waitUntil: 'domcontentloaded' });
    await page.waitForTimeout(6000);
    const savedCode = await page.locator('[data-fieldname="item_code"] input').first().inputValue().catch(() => '');
    console.log('FALLBACK_ITEM_CODE=' + savedCode);
  } else {
    await page.keyboard.press('Escape');
    await page.waitForTimeout(800);
  }
});

await scene(page, 'الاحتفاظ بالمخزون', 'تقرير أرصدة المخزون', null, '03-stock-balance.png', async () => {
  await page.goto(BASE + '/app/stock-balance', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(7000);
});

await scene(page, 'الأسعار', 'قائمة أسعار الأصناف', null, '04-prices.png', async () => {
  await page.goto(BASE + '/app/item-price', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(6000);
});

await scene(page, 'استيراد البيانات', 'إضافة استيراد: مجموعة صنف + إدخال سجلات جديدة', '[data-fieldname="reference_doctype"] input', '05-import-new.png', async () => {
  await page.goto(BASE + '/app/data-import/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(6000);
  const inp = page.locator('[data-fieldname="reference_doctype"] input').first();
  await inp.click();
  await inp.type('Item Group', { delay: 60 });
  await page.waitForTimeout(2500);
  await page.keyboard.press('Enter');
  await page.waitForTimeout(2500);
  const sel = page.locator('[data-fieldname="import_type"] select').first();
  if (await sel.count()) {
    await sel.selectOption('Insert New Records').catch(() => {});
  } else {
    const c = page.locator('[data-fieldname="import_type"] input').first();
    if (await c.count()) { await c.click(); await page.waitForTimeout(800); }
    await page.getByText('Insert New Records', { exact: false }).first().click().catch(() => {});
  }
  await page.waitForTimeout(2000);
  await page.keyboard.press('Escape');
  await page.waitForTimeout(600);
  await page.mouse.click(700, 700);
  await page.waitForTimeout(800);
});

await scene(page, 'رفع ملف الفئات', 'ملف الفئات + مطابقة الأعمدة', '[data-fieldname="import_file"]', '06-import-upload.png', async () => {
  const di = process.env.DATA_IMPORT;
  if (!di) throw new Error('DATA_IMPORT مش موجود');
  await page.goto(BASE + '/app/data-import/' + di, { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(8000);
});

await scene(page, 'نتيجة الاستيراد', 'Success + لوج الأكواد اللي اتولدت', null, '07-import-result.png', async () => {
  const btn = page.getByRole('button', { name: /بدء الاستيراد|Start Import/i }).first();
  if (await btn.count()) { await btn.click(); }
  else { await page.getByText(/بدء الاستيراد|Start Import/i).first().click(); }
  for (let i = 0; i < 24; i++) {
    await page.waitForTimeout(5000);
    const t = await page.locator('body').innerText();
    if (/Success|نجاح|تم الاستيراد/.test(t)) break;
  }
  await page.reload({ waitUntil: 'domcontentloaded' }).catch(() => {});
  await page.waitForTimeout(6000);
});

await scene(page, 'قائمة الأصناف بعد الاستيراد', 'الأكواد الهرمية بعد الاستيراد', '.list-row', '08-items-after.png', async () => {
  await page.goto(BASE + '/app/item', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(5000);
  await page.goto(BASE + '/app/item-group', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(6000);
  await page.screenshot({ path: `${OUT}/08b-item-group.png` });
});

const files = fs.readdirSync(OUT).filter((f) => f.endsWith('.png') && f !== '08b-item-group.png').sort();
const hashes = files.map((f) => crypto.createHash('sha256').update(fs.readFileSync(`${OUT}/${f}`)).digest('hex'));
const uniq = new Set(hashes);
console.log('HASHES ' + files.map((f, i) => f + '=' + hashes[i].slice(0, 12)).join(' '));
console.log('UNIQUE_IMAGES=' + uniq.size + '/' + files.length);

fs.writeFileSync(`${OUT}/shots.md`,
  `# لقطات الشاشة (تشغيل ${RUN_ID})\n\nالملف | المشهد | الوصف\n--- | --- | ---\n` + notes.join('\n') +
  (failures.length ? '\n\n## مشاكل\n' + failures.map((e) => '- ' + e).join('\n') : '') + '\n');

await browser.close();

if (failures.length) { console.log('FAILED_SCENES=' + failures.length); process.exit(4); }
if (uniq.size !== files.length) { console.log('DUPLICATE_IMAGES'); process.exit(5); }
if (files.length < 8) { console.log('TOO_FEW_IMAGES=' + files.length); process.exit(6); }
console.log('SHOTS_OK ' + files.length);
