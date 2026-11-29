// @ts-check
const { test, expect } = require('@playwright/test');

/**
 * UI translation end-to-end tests for EmergenceSystem.
 *
 * i18n.js translates the UI from the curated dictionaries in i18n_dict.js,
 * caches the resulting map in localStorage keyed by language, and re-applies
 * it from cache on boot() for subsequent page loads.
 *
 * Prerequisites: emquest running on :8079 (baseURL, see playwright.config.js).
 * A live mesh is not required — these tests only touch the settings modal and
 * static UI chrome.
 */

test.describe('UI translation', () => {

  test('applies a chosen language to the UI', async ({ page }) => {
    await page.goto('/');

    await page.click('#settings-btn');
    await page.fill('#set-lang', 'Français');
    await page.click('#set-lang-apply');

    const heading = page.locator('h1[data-i18n]');
    await expect(heading).toHaveText('Découverte distribuée.');
  });

  test('persists the language across reload', async ({ page }) => {
    await page.goto('/');

    await page.click('#settings-btn');
    await page.fill('#set-lang', 'Français');
    await page.click('#set-lang-apply');

    const heading = page.locator('h1[data-i18n]');
    await expect(heading).toHaveText('Découverte distribuée.');

    // boot() must apply the cached translation map from localStorage.
    await page.reload();

    await expect(heading).toHaveText('Découverte distribuée.');
  });

});
