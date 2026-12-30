import { chromium } from 'playwright';
import fs from 'fs';

const BASE = 'http://localhost:8000';
const OUT = 'demo-shots';
const notes = [];
const errors = [];
let n = 0;

async function shot(page, title, desc) {
  n += 1;
  const name = String(n).padStart(2, '0') + '.png';
  try {
    await page.waitForTimeout(1500);
    await page.screenshot({ path: `${OUT}/${name}`, fullPage: false });
    notes.push(`${name} | ${title} | ${desc}`);
    console.log('SHOT ' + name + ' ' + title);
  } catch (e) {
    errors.push(`shot ${name} ${title}: ${e.message}`);
    console.log('SHOT_FAIL ' + name + ' ' + e.message);
  }
}

async function scene(page, title, desc, fn) {
  try {
    await fn();
  } catch (e) {
    errors.push(`${title}: ${e.message}`);
    console.log('SCENE_FAIL ' + title + ' :: ' + e.message);
  }
  await shot(page, title, desc);
}

async function setLink(page, fieldname, value) {
  const input = page.locator(`[data-fieldname="${fieldname}"] input`).first();
  await input.click();
  await input.fill('');
  await input.type(value, { delay: 60 });
  await page.waitForTimeout(2500);
  await page.keyboard.press('ArrowDown').catch(() => {});
  await page.keyboard.press('Enter').catch(() => {});
  await page.waitForTimeout(1500);
}

const browser = await chromium.launch();
const ctx = await browser.newContext({
  viewport: { width: 1920, height: 1080 },
  locale: 'ar-EG',
  deviceScaleFactor: 1,
});
const page = await ctx.newPage();
page.setDefaultTimeout(60000);

await page.goto(BASE + '/login', { waitUntil: 'domcontentloaded' });
await page.fill('#login_email', 'Administrator');
await page.fill('#login_password', 'admin');
await page.click('.btn-login');
await page.waitForURL(/\/app/, { timeout: 90000 });
console.log('LOGIN_OK ' + page.url());

await scene(page, 'قائمة الأصناف', 'قائمة الأصناف بالأكواد الهرمية', async () => {
  await page.goto(BASE + '/app/item', { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.list-row, .grid-row', { timeout: 60000 });
  await page.waitForTimeout(3000);
});

await scene(page, 'إضافة صنف', 'الاسم والكود اللي اتولد لوحده من السكربت', async () => {
  await page.goto(BASE + '/app/item/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(4000);
  const stamp = Date.now().toString().slice(-5);
  const nameInput = page.locator('[data-fieldname="item_name"] input').first();
  await nameInput.click();
  await nameInput.type('صنف تجريبي ' + stamp, { delay: 40 });
  await page.keyboard.press('Tab');
  await page.waitForTimeout(4000);
  const code = await page.locator('[data-fieldname="item_code"] input').first().inputValue().catch(() => '');
  console.log('GENERATED_CODE=' + code);
});

await scene(page, 'الاحتفاظ بالمخزون', 'تقرير أرصدة المخزون', async () => {
  await page.goto(BASE + '/app/stock-balance', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(6000);
});

await scene(page, 'الأسعار', 'قائمة أسعار الأصناف', async () => {
  await page.goto(BASE + '/app/item-price', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(5000);
});

await scene(page, 'استيراد البيانات', 'إضافة استيراد جديد: مجموعة صنف + إدخال سجلات جديدة', async () => {
  await page.goto(BASE + '/app/data-import/new', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(5000);
  await setLink(page, 'reference_doctype', 'Item Group');
  await page.waitForTimeout(2000);
  const sel = page.locator('[data-fieldname="import_type"] select').first();
  if (await sel.count()) {
    await sel.selectOption({ label: 'Insert New Records' }).catch(async () => {
      await sel.selectOption('Insert New Records').catch(() => {});
    });
  } else {
    const ctl = page.locator('[data-fieldname="import_type"] input').first();
    await ctl.click();
    await page.waitForTimeout(800);
    await page.getByText('Insert New Records', { exact: false }).first().click().catch(() => {});
  }
  await page.waitForTimeout(2500);
  await page.keyboard.press('Control+S').catch(() => {});
  await page.waitForTimeout(6000);
});

await scene(page, 'رفع ملف الفئات', 'ملف الفئات + مطابقة الأعمدة', async () => {
  const csv = process.env.GROUPS_CSV || '/tmp/groups.csv';
  await page.waitForSelector('input[type=file]', { timeout: 60000 }).catch(() => {});
  await page.setInputFiles('input[type=file]', csv);
  await page.waitForTimeout(8000);
});

await scene(page, 'نتيجة الاستيراد', 'Success + لوج الأكواد اللي اتولدت', async () => {
  const start = page.getByRole('button', { name: /بدء الاستيراد|Start Import/i }).first();
  if (await start.count()) {
    await start.click();
  } else {
    await page.getByText(/بدء الاستيراد|Start Import/i).first().click();
  }
  await page.waitForTimeout(15000);
  for (let i = 0; i < 20; i++) {
    const txt = await page.locator('body').innerText();
    if (/Success|نجاح|نجح/.test(txt)) break;
    await page.waitForTimeout(5000);
  }
});

await scene(page, 'قائمة الأصناف بعد الاستيراد', 'الأكواد الهرمية بعد الاستيراد', async () => {
  await page.goto(BASE + '/app/item-group', { waitUntil: 'domcontentloaded' });
  await page.waitForTimeout(5000);
  await page.screenshot({ path: `${OUT}/08b-item-group.png` });
  await page.goto(BASE + '/app/item', { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.list-row, .grid-row', { timeout: 60000 });
  await page.waitForTimeout(3000);
});

fs.writeFileSync(
  `${OUT}/shots.md`,
  '# لقطات الشاشة\n\nالملف | المشهد | الوصف\n--- | --- | ---\n' + notes.join('\n') + '\n' +
  (errors.length ? '\n## ملاحظات التشغيل\n' + errors.map((e) => '- ' + e).join('\n') + '\n' : '')
);
console.log('DONE ' + n + ' shots, errors=' + errors.length);
await browser.close();
