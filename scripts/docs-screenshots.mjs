#!/usr/bin/env node
// Screenshots for the user guide (docs/images), taken from the docs demo
// (scripts/docs-demo.sh up + tunnel): Playwright with its own Chromium,
// headless, 1440x900, light theme.
//
//   PLAYWRIGHT=<path to the playwright module> \
//   DOCS_DEMO_PASSWORD="$(cat .docs-demo-password)" \
//   DOCS_LANG=en|uk \
//   node scripts/docs-screenshots.mjs [OUT_DIR] [name ...]
//
// DOCS_LANG picks the console's language (default en; OUT_DIR defaults to
// docs/images/<lang>). The Connector shots expect a draft: press "Import
// all into the Connector" once in the demo first (or run the "import" shot).
// CHROMIUM=<path> picks the browser (default: Playwright's own). Names
// limit the run to some shots.
import { createRequire } from "node:module";
import { mkdirSync } from "node:fs";

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT || "playwright");
const CONSOLE = process.env.DOCS_CONSOLE || "http://127.0.0.1:14000";
const password = process.env.DOCS_DEMO_PASSWORD;
if (!password) throw new Error("set DOCS_DEMO_PASSWORD");
const lang = process.env.DOCS_LANG || "en";
const locale = { en: "en-US", uk: "uk-UA" }[lang] || lang;
const out = process.argv[2] || `docs/images/${lang}`;
const only = process.argv.slice(3);
mkdirSync(out, { recursive: true });

// name → what to do before the shot. `page` is signed in.
const shots = {
  "login": { path: "/login", signedOut: true },
  "overview": { path: "/", settle: 6000 },
  "routes": { path: "/routes" },
  "policies": { path: "/policies" },
  "services": { path: "/services" },
  "requests": { path: "/requests", settle: 5000 },
  "proxies": { path: "/proxies" },
  "servers": { path: "/servers" },
  "timeline": { path: "/timeline" },
  "inspector": { path: "/inspector" },
  "tester": {
    path: "/tester",
    act: async (p) => {
      await p.fill("#probe-host", "api.example.com");
      await p.fill("#probe-path", "/v1/orders");
      await p.click("#probe-send");
      await p.waitForSelector("#tester-probe", { timeout: 10000 });
    },
  },
  "certificates": { path: "/certificates" },
  "settings": { path: "/settings" },
  // Draws every route into the demo's draft (never applied).
  "import": {
    path: "/connector",
    noShot: true,
    act: async (p) => { await p.locator("button", { hasText: /Import all|Імпортувати все/ }).click(); },
  },
  // The draft keeps its layout and zoom: lay it out and fit it first.
  "connector": {
    path: "/connector",
    settle: 3000,
    act: async (p) => {
      await p.locator("button", { hasText: /Tidy up|Упорядкувати/ }).click();
      await p.waitForTimeout(800);
      await p.locator(".react-flow__controls-fitview").click();
    },
  },
  "connector-detail": {
    path: "/connector",
    settle: 2000,
    act: async (p) => {
      // The API's policy block: select it (its options show on the right),
      // then zoom in around it with the wheel.
      await p.locator(".react-flow__controls-fitview").click();
      await p.waitForTimeout(600);
      const node = p.locator(".react-flow__node", { hasText: "cors" }).first();
      await node.click();
      const box = await node.boundingBox();
      await p.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
      for (let i = 0; i < 4; i++) { await p.mouse.wheel(0, -120); await p.waitForTimeout(150); }
    },
  },
};

const browser = await chromium.launch({
  headless: true,
  ...(process.env.CHROMIUM ? { executablePath: process.env.CHROMIUM } : {}),
});

async function context() {
  const ctx = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    deviceScaleFactor: 1,
    colorScheme: "light",
    locale,
    timezoneId: "UTC",
  });
  await ctx.addInitScript(() => { try { localStorage.setItem("phx:theme", "light"); } catch {} });
  return ctx;
}

async function signIn(page) {
  await page.goto(`${CONSOLE}/login`);
  await page.fill('input[name$="[username]"]', "admin");
  await page.fill('input[name$="[password]"]', password);
  await Promise.all([page.waitForURL((u) => !u.pathname.startsWith("/login")), page.click("#login-submit")]);
}

const signedIn = await context();
const page = await signedIn.newPage();
await signIn(page);

for (const [name, shot] of Object.entries(shots)) {
  if (only.length && !only.includes(name)) continue;
  let p = page;
  let ctx = null;
  if (shot.signedOut) { ctx = await context(); p = await ctx.newPage(); }
  await p.goto(`${CONSOLE}${shot.path}`);
  await p.waitForLoadState("networkidle").catch(() => {});
  // LiveView connected (its socket adds phx-connected to the main view).
  await p.waitForSelector(".phx-connected", { timeout: 10000 }).catch(() => {});
  await p.waitForTimeout(shot.settle ?? 1500);
  if (shot.act) { await shot.act(p); await p.waitForTimeout(1500); }
  if (!shot.noShot) {
    await p.screenshot({ path: `${out}/${name}.png` });
    console.log(`${out}/${name}.png`);
  }
  if (ctx) await ctx.close();
}

await browser.close();
