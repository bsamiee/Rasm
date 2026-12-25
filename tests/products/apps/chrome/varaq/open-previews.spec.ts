import { expect } from '@playwright/test';
import type { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { SwitcherPage } from '#/switcher-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const picturedUrls = (extension: ChromeExtension) =>
    extension.startWorker().then((worker) =>
        worker.evaluate(async () => {
            const [stored] = await indexedDB.databases();
            const read = Promise.withResolvers<readonly IDBValidKey[]>();
            const opening = stored?.name === undefined ? undefined : indexedDB.open(stored.name);
            opening?.addEventListener('success', () => {
                const { result } = opening;
                const keys = result.transaction('keyval').objectStore('keyval').getAllKeys();
                keys.addEventListener('success', () => {
                    result.close();
                    read.resolve(keys.result);
                });
            });
            return opening === undefined ? [] : read.promise;
        }),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

it('takes no picture of a page while the panel covers it', async ({ page, context, extension, switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open();
    await expect.poll(() => picturedUrls(extension)).toContain('https://origin.test/');
    await context.route('https://beside.test/', (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Beside</title>' }));
    await switcher.triggerAction();

    await page.evaluate(() => {
        history.pushState(null, '', '/covered');
    });

    const worker = await extension.startWorker();
    await worker.evaluate(() => browser.windows.create({ url: 'https://beside.test/', focused: false }));
    await expect.poll(() => picturedUrls(extension)).toContain('https://beside.test/');
    expect(await picturedUrls(extension)).not.toContain('https://origin.test/covered');
});

it('deletes the picture of a page once its tab closes, where no page left can be pictured', async ({ page, extension, switcher }) => {
    const tab = await switcher.openTab('https://gone.test/', 'Gone');
    await expect.poll(() => picturedUrls(extension)).toContain('https://gone.test/');
    await page.goto('chrome://version/');
    await page.bringToFront();

    await tab.close();

    await expect.poll(() => picturedUrls(extension)).not.toContain('https://gone.test/');
});
