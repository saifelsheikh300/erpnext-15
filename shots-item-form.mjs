import { chromium } from 'playwright';
import fs from 'fs';

const BASE = 'http://localhost:8000';
const RUN_ID = process.env.RUN_ID || 'local';
const TAG = process.env.TAG || 'after';           // before | after
const OUT = `demo-shots/${RUN_ID}`;
fs.mkdirSync(OUT, { recursive: true });

const browser = await chromium.launch();
const ctx = await browser.newContext({ viewport: { width: 1920, height: 1080 }, locale: 'ar-EG' });
const page = await ctx.newPage();
page.setDefaultTimeout(60000);

await page.goto(BASE + '/login', { waitUntil: 'domcontentloaded' });
let loggedIn = /\/app/.test(page.url());
if (!loggedIn) {
  try {
    await page.waitForSelector('#login_email', { timeout: 20000 });
  } catch (e) {
    console.log('LOGIN_FORM_MISSING url=' + page.url());
    await page.screenshot({ path: `${OUT}/login-debug-${TAG}.png` });
    await page.goto(BASE + '/login#login', { waitUntil: 'domcontentloaded' });
    await page.waitForTimeout(4000);
  }
  if (await page.locator('#login_email').count()) {
    await page.fill('#login_email', 'Administrator');
    await page.fill('#login_password', 'admin');
    await page.click('.btn-login');
    await page.waitForTimeout(8000);
  }
}
console.log('LOGIN ' + page.url());

async function snap(name) {
  await page.waitForTimeout(1200);
  await page.screenshot({ path: `${OUT}/${name}` });
  console.log('SHOT ' + name + ' :: ' + page.url());
}

// فورم صنف جديد
await page.goto(BASE + '/app/item/new', { waitUntil: 'domcontentloaded' });
await page.waitForTimeout(9000);
const nm = page.locator('[data-fieldname="item_name"] input').first();
await nm.click();
await nm.fill('جبنة رومي كيلو');
await page.keyboard.press('Tab');
await page.waitForTimeout(1000);
const gi = page.locator('[data-fieldname="item_group"] input').first();
await gi.click(); await gi.fill('أجبان');
await page.waitForTimeout(2200);
const opt = page.locator('.awesomplete ul li, .awesomplete li').first();
if (await opt.count()) await opt.click(); else await page.keyboard.press('Enter');
await page.waitForTimeout(1500);

// ترتيب الحقول الظاهرة زي ما هي على الشاشة
const order = await page.evaluate(() => {
  const out = [];
  document.querySelectorAll('.form-layout .frappe-control[data-fieldname]').forEach((el) => {
    const fn = el.getAttribute('data-fieldname');
    if (!fn) return;
    const r = el.getBoundingClientRect();
    if (r.width > 0 && r.height > 0) out.push(fn);
  });
  return out.slice(0, 12);
});
console.log('FORM_ORDER=' + order.join(','));

// فوق الفورم
await page.evaluate(() => window.scrollTo(0, 0));
await page.locator('.form-layout').first().scrollIntoViewIfNeeded().catch(() => {});
await snap(`${TAG}-01-form-top.png`);

// آخر الفورم: القسم
const sec = page.locator('.section-head:has-text("إيزي أوردرز و ETA"), .form-section:has-text("إيزي أوردرز و ETA")').first();
const hasSec = await sec.count();
console.log('HAS_SECTION=' + (hasSec ? '1' : '0'));
if (hasSec) {
  await sec.scrollIntoViewIfNeeded().catch(() => {});
  await page.waitForTimeout(1500);
  await snap(`${TAG}-02-section-collapsed.png`);
  // نفتح القسم
  await sec.click().catch(() => {});
  await page.waitForTimeout(2000);
  await sec.scrollIntoViewIfNeeded().catch(() => {});
  await snap(`${TAG}-03-section-open.png`);
} else {
  // لو مفيش قسم: صوّر آخر الفورم زي ما هو
  await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await page.waitForTimeout(1500);
  await snap(`${TAG}-02-form-bottom.png`);
}

const body = await page.locator('body').innerText().catch(() => '');
const wanted = ['كود الصنف عند ETA', 'نوع كود ETA', 'وحدة القياس عند ETA', 'SKU في إيزي أوردرز'];
console.log('ETA_FIELDS_ON_SCREEN=' + wanted.map((w) => (body.includes(w) ? '1' : '0')).join(''));

await browser.close();
console.log('SHOTS_DONE ' + TAG);
