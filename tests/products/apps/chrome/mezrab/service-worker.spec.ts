import { type BrowserContext, expect, type Page } from '@playwright/test';
import type { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { ToastPage } from '#/toast-page';

// --- [CONSTANTS] -----------------------------------------------------------------------

const it = ToastPage.test;

// --- [OPERATIONS] ----------------------------------------------------------------------

const copied = (page: Page) => page.evaluate(() => navigator.clipboard.readText());

// --- [COMPOSITION] ---------------------------------------------------------------------

it('copies the URL of the tab with its query, fragment, and non-ASCII characters as the URL standard serializes them', async ({ page, extension, toast }) => {
    await toast.open({ url: 'https://page.test/café/naïve?q=ü&r=a b#ß' });

    await extension.act(page);

    await expect.poll(() => copied(page)).toBe('https://page.test/caf%C3%A9/na%C3%AFve?q=%C3%BC&r=a%20b#%C3%9F');
});

it('copies on the first action after its service worker stopped', async ({ page, extension, toast }) => {
    await toast.open({ url: 'https://page.test/after-idle' });
    await extension.stop();

    await extension.act(page);

    await expect.poll(() => copied(page)).toBe('https://page.test/after-idle');
});

(
    [
        { refusal: 'a chrome:// page, which activeTab never opens', reason: 'unreadable', badge: '✕', clipboard: 'https://page.test/before', reach: (tab: Page) => tab.goto('chrome://version/') },
        {
            refusal: 'a page whose clipboard refuses the link',
            reason: 'uncopied',
            badge: '✕',
            clipboard: 'https://page.test/before',
            reach: (tab: Page, _context: BrowserContext, { worker }: ChromeExtension) =>
                tab.goto('https://page.test/refused').then(() =>
                    worker.evaluate(() => {
                        navigator.clipboard.writeText = () => Promise.reject(new DOMException('Write refused', 'NotAllowedError'));
                    }),
                ),
        },
        {
            refusal: 'an SVG document, which takes no toast',
            reason: 'unconfirmed',
            badge: '✓',
            clipboard: 'https://image.test/mark.svg',
            reach: (tab: Page, context: BrowserContext) => context.route('https://image.test/mark.svg', (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg"/>' })).then(() => tab.goto('https://image.test/mark.svg')),
        },
    ] as const
).forEach(({ refusal, reason, badge, clipboard, reach }) =>
    it(`badges ${badge} with its reason until another page loads, draws no toast, and leaves ${clipboard} on the clipboard on ${refusal}`, async ({ page, context, extension, toast }) => {
        await toast.open({ url: 'https://page.test/before' });
        await extension.act(page);
        await expect.poll(() => copied(page)).toBe('https://page.test/before');
        const tab = await context.newPage();
        await reach(tab, context, extension);
        const unmarked = await extension.toolbar(tab);
        const title = await extension.worker.evaluate((key) => browser.i18n.getMessage(key), reason);

        await extension.act(tab);

        await expect.poll(() => extension.toolbar(tab)).toStrictEqual({ badge, title });
        await expect(tab.locator('mezrab-toast')).toHaveCount(0);
        await tab.goto('https://page.test/after');
        await expect.poll(() => extension.toolbar(tab)).toStrictEqual(unmarked);
        await page.bringToFront();
        expect(await copied(page)).toBe(clipboard);
    }),
);
