// Web UI smoke test (docs/design/infrastructure.md "Web UI のスモークテスト").
// Runs against an already running server; the CI build job boots the
// image it just built and passes its URL and an activation URL from
// `ota-box create-admin`. Run with: npm test
import { defineConfig, devices } from "@playwright/test";

export default defineConfig({
  testDir: ".",
  testMatch: "*.spec.mjs",
  // The tests share one admin account and build on each other.
  workers: 1,
  fullyParallel: false,
  retries: 0,
  forbidOnly: !!process.env.CI,
  reporter: "list",
  timeout: 60_000,
  expect: { timeout: 10_000 },
  outputDir: "test-results",
  use: {
    ...devices["Desktop Chrome"],
    baseURL: process.env.OTA_BOX_BASE_URL ?? "http://localhost:8080",
    locale: "ja-JP",
    trace: "off",
    screenshot: "only-on-failure",
  },
});
