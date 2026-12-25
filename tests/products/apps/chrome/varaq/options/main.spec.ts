import { expect } from '@playwright/test';
import { SwitcherPage } from '#/switcher-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

it('puts the stored color back and says so when Chrome refuses to save a color or a reset', async ({ page, extension }) => {
    await page.goto(`${extension.origin}options/page.html`);
    const accent = page.getByLabel('Ring and caret');
    const refusal = 'Chrome did not save this color';
    await accent.fill('#112233');
    await expect.poll(() => page.evaluate(() => browser.storage.sync.get('accent'))).toStrictEqual({ accent: '#112233' });
    await page.evaluate(() => {
        const refuse = () => Promise.reject(new Error('Quota exceeded'));
        Object.assign(browser.storage.sync, { set: refuse, remove: refuse });
    });

    await accent.fill('#445566');
    await expect(accent).toHaveJSProperty('validationMessage', refusal);
    await expect(accent).toHaveValue('#112233');
    await accent.evaluate((input: HTMLInputElement) => {
        input.setCustomValidity('');
    });
    await page.getByRole('button', { name: 'Reset colors' }).click();

    await expect(accent).toHaveJSProperty('validationMessage', refusal);
    await expect(accent).toHaveValue('#112233');
});
