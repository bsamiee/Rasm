import process from 'node:process';
import { expect } from '@playwright/test';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { SwitcherPage } from '#/switcher-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

it.use({ launchOptions: { env: { ...process.env, LANGUAGE: 'he' } } });

// --- [TESTS] ---------------------------------------------------------------------------

it('steps on toward the left and points its counters outward where Chrome reads right to left', async ({ page, switcher }) => {
    await Effect.forEach(Array.range(1, 7), (index) => Effect.promise(() => switcher.openTab(`https://site-${index}.test/`, `Site ${index}`)), { discard: true }).pipe(Effect.runPromise);
    await switcher.open();
    const panel = await switcher.triggerAction();
    await expect(panel.locator('html')).toHaveAttribute('dir', 'rtl');
    await expect(SwitcherPage.selected(panel)).toHaveText('Site 7');

    await page.keyboard.press('ArrowLeft');

    await expect(SwitcherPage.selected(panel)).toHaveText('Site 6');
    await expect(panel.getByRole('button', { name: /next tabs/v })).toHaveText(/^‹ [1-9]\d*$/v);
    await panel.getByRole('button', { name: /next tabs/v }).click();
    await expect(panel.getByRole('button', { name: /previous tabs/v })).toHaveText(/^[1-9]\d* ›$/v);
    expect(await scanAccessibility(panel.locator(':root'), { exclude: ['.search-bar'] })).toStrictEqual(await SwitcherPage.overPreviews(panel));
});
