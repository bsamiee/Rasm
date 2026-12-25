import { expect } from '@playwright/test';
import { SwitcherPage } from '#/switcher-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

it('takes no picture of a page while the panel covers it', async ({ page, context, extension, switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open();
    await expect.poll(() => switcher.previewedUrls()).toContain('https://origin.test/');
    await context.route('https://beside.test/', (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Beside</title>' }));
    await switcher.triggerAction();

    await page.evaluate(() => {
        history.pushState(null, '', '/covered');
    });

    const worker = await extension.startWorker();
    await worker.evaluate(() => browser.windows.create({ url: 'https://beside.test/', focused: false }));
    await expect.poll(() => switcher.previewedUrls()).toContain('https://beside.test/');
    expect(await switcher.previewedUrls()).not.toContain('https://origin.test/covered');
});

it('deletes the picture of a page once its tab closes, where no page left can be pictured', async ({ page, switcher }) => {
    const tab = await switcher.openTab('https://gone.test/', 'Gone');
    await expect.poll(() => switcher.previewedUrls()).toContain('https://gone.test/');
    await page.goto('chrome://version/');
    await page.bringToFront();

    await tab.close();

    await expect.poll(() => switcher.previewedUrls()).not.toContain('https://gone.test/');
});
