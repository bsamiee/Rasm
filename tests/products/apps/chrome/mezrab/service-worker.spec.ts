import { cpSync } from 'node:fs';
import { type BrowserContext, expect, type Page } from '@playwright/test';
import { builtApp } from '@rasm/testing/built-app';
import type { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { ToastPage } from '#/toast-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readClipboard = (page: Page) => page.evaluate(() => navigator.clipboard.readText());

// --- [FIXTURES] ------------------------------------------------------------------------

const it = ToastPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

it('copies the full serialized URL and replaces it on the first action after the service worker stops', async ({ page, extension, toast }) => {
    await toast.open({ url: 'https://page.test/café/naïve?q=ü&r=a b#ß' });
    await extension.triggerAction(page);
    await expect.poll(() => readClipboard(page)).toBe('https://page.test/caf%C3%A9/na%C3%AFve?q=%C3%BC&r=a%20b#%C3%9F');
    await toast.open({ url: 'https://page.test/after-idle' });
    await extension.stopWorker();

    await extension.triggerAction(page);

    await expect.poll(() => readClipboard(page)).toBe('https://page.test/after-idle');
});

it("opens Chrome's shortcuts page where another extension holds its key as it is installed", async ({ browser, context, extension }, info) => {
    await extension.startWorker();
    const path = info.outputPath('mezrab');
    cpSync(builtApp(import.meta.resolve('@rasm/mezrab/package.json')).outDir, path, { recursive: true });
    const session = await browser.newBrowserCDPSession();

    const { id } = await session.send('Extensions.loadUnpacked', { path });

    await expect.poll(() => context.pages().map((page) => page.url())).toContain('chrome://extensions/shortcuts');
    await session.send('Extensions.uninstall', { id });
});

(
    [
        { refusal: 'a chrome:// page, which activeTab never opens', reason: 'unreadable', badge: '✕', clipboard: 'https://page.test/before', reach: (tab: Page) => tab.goto('chrome://version/') },
        {
            refusal: 'a page whose clipboard refuses the link',
            reason: 'uncopied',
            badge: '✕',
            clipboard: 'https://page.test/before',
            reach: async (tab: Page, _context: BrowserContext, extension: ChromeExtension) => {
                await tab.goto('https://page.test/refused');
                const worker = await extension.startWorker();
                await worker.evaluate(() => {
                    navigator.clipboard.writeText = () => Promise.reject(new DOMException('Write refused', 'NotAllowedError'));
                });
            },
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
        await extension.triggerAction(page);
        await expect.poll(() => readClipboard(page)).toBe('https://page.test/before');
        const tab = await context.newPage();
        await reach(tab, context, extension);
        const initialToolbar = await extension.readAction(tab);
        const title = await extension.startWorker().then((worker) => worker.evaluate((key) => browser.i18n.getMessage(key), reason));

        await extension.triggerAction(tab);

        await expect.poll(() => extension.readAction(tab)).toStrictEqual({ badge, title });
        await expect(tab.locator('mezrab-toast')).toHaveCount(0);
        await tab.goto('https://page.test/after');
        await expect.poll(() => extension.readAction(tab)).toStrictEqual(initialToolbar);
        await page.bringToFront();
        expect(await readClipboard(page)).toBe(clipboard);
    }),
);
