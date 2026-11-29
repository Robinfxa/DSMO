// A plugin can leave the Agent preset new conversations use unmountable (dsh-go-purge rewrites
// engine files; the engine then reports `tool-workflow (…): waiting for workflowEngine`) and every
// send fails with that one English line. store.ts explainSendError says which preset, sends the
// user to Agent 预设, and points at 本机引擎 › 修复引擎文件 (bridge engine.repair, native patch 0015).
// #broken-preset makes 「破甲模式」 the broken default. Runs the built prototype (npm run build:proto).
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { mkdirSync } from 'node:fs';
const require = createRequire(process.env.PW_NODE_MODULES ?? '/opt/npm-tools/node_modules/');
const { chromium } = require('playwright');
const here = dirname(fileURLToPath(import.meta.url));
const url = 'file://' + join(here, '..', 'dist-proto', 'index.html');
const shots = join(here, 'shots', 'brokenpreset');
mkdirSync(shots, { recursive: true });
const errors = [];
const check = (ok, what) => {
  console.log((ok ? 'ok   ' : 'FAIL ') + what);
  if (!ok) errors.push(what);
};
const browser = await chromium.launch({ executablePath: process.env.CHROME ?? '/usr/bin/google-chrome', args: ['--no-sandbox'] });
const ctx = await browser.newContext({ viewport: { width: 360, height: 780 }, deviceScaleFactor: 2, hasTouch: true, isMobile: true });
const page = await ctx.newPage();
page.on('pageerror', (e) => errors.push(e.message));
const wait = (ms) => page.waitForTimeout(ms);
const shot = (n) => page.screenshot({ path: join(shots, `${n}.png`) });
const body = () => page.evaluate(() => document.body.innerText);
await page.goto(`${url}#broken-preset`);
await wait(900);

// 1. sending in a new conversation: the dialog names the preset instead of the bare English line
const sendText = async (text) => {
  await page.fill('#input', text);
  await page.click('#sendBtn');
};
await sendText('1');
await page.waitForSelector('.m-alert', { timeout: 5000 }).catch(() => {});
const alert = (await page.textContent('.m-alert').catch(() => '')) ?? '';
check(alert.includes('Agent 预设加载失败') && alert.includes('破甲模式'), 'send: says the default preset 破甲模式 failed to load');
check(alert.includes('waiting for workflowEngine'), 'send: shows the engine\'s reason');
check(alert.includes('修复引擎文件'), 'send: points at 修复引擎文件');
check((await page.inputValue('#input')) === '1', 'send: the text stays in the box');
await shot('1-dialog');

// 2. 去 Agent 预设: the broken one is marked; 标准 becomes the default
await page.click('.m-alert-btns button >> nth=-1');
await wait(800);
check((await body()).includes('加载失败'), 'presets: the broken preset is marked');
await shot('2-presets');
await page.click('.plg-row:has-text("标准")');
await wait(300);
await page.click('.plg-btn:has-text("设为新对话默认")');
await wait(700);
await page.click('[aria-label="返回"] >> nth=-1');
await wait(500);

// 3. sending again now works
await sendText('1');
await wait(1500);
check(!(await page.isVisible('.m-alert')), 'after switching: no dialog');
check((await page.inputValue('#input')) === '', 'after switching: sent');
await shot('3-sent');

// 4. 本机引擎 › 修复引擎文件
await page.click('[aria-label="打开边栏"]');
await wait(400);
await page.click('.m-me [aria-label="设置"]');
await wait(450);
await page.click('.m-row:has-text("本机引擎")');
await wait(600);
check(await page.isVisible('.plg-link:has-text("修复引擎文件")'), 'engine page: has 修复引擎文件');
await page.click('.plg-link:has-text("修复引擎文件")');
await wait(300);
const confirmText = (await page.textContent('.m-alert').catch(() => '')) ?? '';
check(confirmText.includes('对话、设置、插件和技能都不动'), 'repair: says conversations stay');
await shot('4-repair-confirm');
await page.click('.m-alert-btns button >> nth=-1');
await page.waitForSelector('.toast:has-text("引擎文件已修复")', { timeout: 8000 }).catch(() => {});
check(await page.isVisible('.toast:has-text("引擎文件已修复")'), 'repair: done and says so');
await wait(1700);
check((await body()).includes('运行中'), 'repair: the engine runs again');
await shot('5-repaired');

await ctx.close();
await browser.close();
console.log(errors.length ? `\n${errors.length} problem(s):\n${errors.join('\n')}` : '\nall good');
process.exit(errors.length ? 1 : 0);
