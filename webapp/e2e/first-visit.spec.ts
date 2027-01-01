import { test, expect } from '@playwright/test'

// Signed out, on a browser that has never opened the app.
test.use({ storageState: { cookies: [], origins: [] } })

// The service worker takes control moments after the first visit loads.
// src/pwa.ts used to reload the page then, wiping a half-typed sign-in form.
test('the service worker taking over on a first visit does not wipe the sign-in form', async ({ page }) => {
  await page.goto('/')
  const sw = await page.request.get('/sw.js')
  test.skip(!sw.headers()['content-type']?.includes('javascript'), 'No service worker on the dev server; needs the production build')

  const email = page.getByLabel('Email')
  await email.fill('someone@example.com')
  let reloaded = false
  page.on('framenavigated', () => { reloaded = true })
  await expect.poll(
    () => page.evaluate(() => Boolean(navigator.serviceWorker.controller)).catch(() => false),
    { timeout: 15_000 }
  ).toBe(true)
  // A reload would start straight after control changes; give it time to land.
  await page.waitForTimeout(1_000)
  expect(reloaded).toBe(false)
  await expect(email).toHaveValue('someone@example.com')
})
