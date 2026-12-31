import { expect, type Page } from '@playwright/test';
import { SwitcherPage } from '#/switcher-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const accentOf = (page: Page) => page.getByLabel('Ring and caret');

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

(
    [
        { change: 'a color', make: (page: Page) => accentOf(page).fill('#445566') },
        { change: 'a reset', make: (page: Page) => page.getByRole('button', { name: 'Reset colors' }).click() },
    ] as const
).forEach(({ change, make }) =>
    it(`puts the stored color back and says so when Chrome refuses to save ${change}`, async ({ page, extension }) => {
        await page.goto(`${extension.origin}options/page.html`);
        const accent = accentOf(page);
        await accent.fill('#112233');
        await expect.poll(() => page.evaluate(() => browser.storage.sync.get('accent'))).toStrictEqual({ accent: '#112233' });
        await page.evaluate(() => {
            const refuse = () => Promise.reject(new Error('Quota exceeded'));
            Object.assign(browser.storage.sync, { set: refuse, remove: refuse });
        });

        await make(page);

        await expect(accent).toHaveAccessibleDescription('Chrome did not save this color');
        await expect(accent).toHaveValue('#112233');
    }),
);
