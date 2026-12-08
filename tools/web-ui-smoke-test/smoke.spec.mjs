// Smoke test for the Web UI (server/Sources/App/Resources/web-ui.js).
// Every screen is drawn by that one script, so a syntax error or an
// uncaught exception there breaks every screen while the Swift tests
// stay green. This opens the main screens in a real browser and
// fails when one does not render its heading, shows an error, or
// throws (including CSP violations, which Chromium reports on the
// console).
//
// It needs a running server and the activation URL of a fresh admin
// account (`ota-box create-admin`, printed when mail is not
// configured). The CI build job provides both; see
// docs/design/infrastructure.md "Web UI のスモークテスト".
//   OTA_BOX_BASE_URL        server URL (default http://localhost:8080)
//   OTA_BOX_ACTIVATION_URL  the activation URL printed by create-admin
import { createHmac } from "node:crypto";
import { expect, test } from "@playwright/test";

const activationURL = process.env.OTA_BOX_ACTIVATION_URL;
const email = process.env.OTA_BOX_ADMIN_EMAIL ?? "smoke-admin@example.com";
const password = "smoke-test-password-4821";

// RFC 6238 TOTP with the server's parameters (SHA-1, 6 digits, 30 s).
function totp(base32Secret, time = Date.now()) {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
  let bits = "";
  for (const c of base32Secret.replace(/=+$/, "").toUpperCase()) {
    const v = alphabet.indexOf(c);
    if (v < 0) throw new Error(`invalid base32 character: ${c}`);
    bits += v.toString(2).padStart(5, "0");
  }
  const bytes = [];
  for (let i = 0; i + 8 <= bits.length; i += 8) bytes.push(parseInt(bits.slice(i, i + 8), 2));
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(Math.floor(time / 1000 / 30)));
  const mac = createHmac("sha1", Buffer.from(bytes)).update(counter).digest();
  const offset = mac[mac.length - 1] & 0x0f;
  const code = (mac.readUInt32BE(offset) & 0x7fffffff) % 1_000_000;
  return String(code).padStart(6, "0");
}

test.describe.configure({ mode: "serial" });

/** @type {import("@playwright/test").Page} */
let page;
/** Uncaught exceptions and console errors since the last check. */
let problems = [];

test.beforeAll(async ({ browser }) => {
  page = await browser.newPage();
  page.on("pageerror", (error) => problems.push(`pageerror: ${error.message}`));
  page.on("console", (message) => {
    // Failed API calls are logged as "Failed to load resource" (e.g.
    // the expected 401 from /account on the login screen). The screen
    // headings below catch the unexpected ones.
    if (message.type() === "error" && !message.text().startsWith("Failed to load resource")) {
      problems.push(`console: ${message.text()}`);
    }
  });
});

test.afterAll(async () => {
  await page?.close();
});

/** Opens a screen and checks that it rendered without errors. */
async function openScreen(path, heading) {
  problems = [];
  await page.goto(path);
  await expect(page.locator("#main h1").first()).toHaveText(heading);
  await page.waitForLoadState("networkidle");
  await expect(page.locator("#main .error:visible")).toHaveCount(0);
  expect(problems, `errors on ${path}`).toEqual([]);
}

/** Calls the JSON API from the page, with the session's CSRF token. */
async function api(path, body) {
  return page.evaluate(
    async ({ path, body }) => {
      const account = await (await fetch("/account")).json();
      const isForm = body && body.__form;
      let payload;
      const headers = { "X-CSRF-Token": account.csrf_token };
      if (isForm) {
        payload = new FormData();
        for (const [name, value] of Object.entries(body.fields)) payload.append(name, value);
        for (const [name, file] of Object.entries(body.files)) {
          payload.append(name, new Blob([file.content]), file.name);
        }
      } else {
        headers["Content-Type"] = "application/json";
        payload = JSON.stringify(body);
      }
      const res = await fetch(path, { method: "POST", headers, body: payload });
      const data = await res.json();
      if (!res.ok) throw new Error(`${path}: ${res.status} ${JSON.stringify(data)}`);
      return data;
    },
    { path, body }
  );
}

test("screens without a session", async () => {
  await openScreen("/login", "ログイン");
  await openScreen("/password-reset", "パスワード再設定");
  await openScreen("/no-such-screen", "見つかりません");
});

test("activation and login", async () => {
  expect(activationURL, "OTA_BOX_ACTIVATION_URL must be set").toBeTruthy();
  const activationPath = new URL(activationURL).pathname;

  // Activation: password, then TOTP registration (QR + secret).
  await openScreen(activationPath, "アカウントの有効化");
  await page.locator("#password").fill(password);
  await page.getByRole("button", { name: "次へ" }).click();
  const secret = (await page.locator("#setup code").textContent()).trim();
  await expect(page.locator("#setup-qr")).toBeVisible();
  await page.locator("#setup #code").fill(totp(secret));
  await page.getByRole("button", { name: "登録する" }).click();
  await expect(page.locator("#main h1")).toHaveText("登録完了");
  const recoveryCode = (await page.locator("#main .grid code").first().textContent()).trim();
  expect(problems).toEqual([]);

  // Login with a recovery code as the second factor: the TOTP code
  // used for activation cannot be used again in the same 30 s step.
  await openScreen("/login", "ログイン");
  await page.locator("#email").fill(email);
  await page.locator("#password").fill(password);
  await page.getByRole("button", { name: "次へ" }).click();
  await expect(page.locator("#main h1")).toHaveText("認証コード");
  await page.locator("#code").fill(recoveryCode);
  await page.getByRole("button", { name: "ログイン" }).click();
  await page.waitForURL("/");
  await expect(page.locator("#main h1").first()).toHaveText("配布ページ");
  expect(problems).toEqual([]);
});

test("screens with an admin session", async () => {
  // One desktop app with a release and a page, so the home and
  // distribution screens render cards, buttons and history.
  await page.goto("/account/settings");
  const users = await page.evaluate(async () => (await fetch("/api/users")).json());
  const admin = users.find((user) => user.email === email);
  const app = await api("/api/apps", { name: "Smoke Desktop", platform: "desktop" });
  await api(`/api/apps/${app.id}/releases`, {
    __form: true,
    fields: { version: "1.0.0", build_number: "1", release_notes: "smoke test" },
    files: { file_linux: { name: "smoke-linux.tar.gz", content: "smoke" } },
  });
  const distributionPage = await api("/api/pages", {
    app_id: app.id,
    name: "Smoke Page",
    release_mode: "latest",
    user_ids: [admin.id],
  });

  await openScreen("/", "配布ページ");
  await expect(page.locator("#main .card h2", { hasText: "Smoke Desktop" })).toBeVisible();
  await openScreen(`/distribution/${distributionPage.id}`, "Smoke Desktop");
  await expect(page.locator("#page-qr")).toBeVisible();
  await openScreen(new URL(distributionPage.page_url).pathname, "Smoke Desktop");
  await openScreen("/account/settings", "アカウント");
  await openScreen("/device-registration", "端末登録");
  await openScreen("/admin", "管理");
  await openScreen("/admin/apps", "アプリ・リリース");
  await openScreen("/admin/pages", "配布ページ");
  await openScreen("/admin/users", "ユーザー");
  await openScreen("/admin/tokens", "APIトークン");
  await openScreen("/admin/devices", "端末");
  await openScreen("/admin/audit-logs", "監査ログ");
  await openScreen("/admin/failed-mail", "送信に失敗したメール");
  await openScreen("/admin/profile-expiry", "プロファイル・証明書の期限");

  // Logout goes back to the login screen.
  problems = [];
  await page.getByRole("button", { name: "ログアウト" }).click();
  await page.waitForURL("/login");
  await expect(page.locator("#main h1")).toHaveText("ログイン");
  expect(problems).toEqual([]);
});
