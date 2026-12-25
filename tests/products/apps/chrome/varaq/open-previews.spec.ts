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

it('pictures the page a tab moves on to while Chrome still has to take the pictures of those before it, and deletes the picture once the tab closes', async ({ page, context, extension, switcher }) => {
    await extension.stopWorker();
    const worker = await extension.startWorker();
    await worker.evaluate(() => {
        const { tabs } = browser;
        const captureVisibleTab = tabs.captureVisibleTab.bind(tabs);
        const delays = [1200, 1200, 600].values();
        const captureLate = (...args: Parameters<typeof captureVisibleTab>) => scheduler.postTask(() => captureVisibleTab(...args), { delay: delays.next().value ?? 0 });
        Object.assign(tabs, { captureVisibleTab: captureLate });
    });
    await context.route('https://gone.test/', (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Gone</title>' }));
    const tab = await switcher.openTab('https://passed.test/', 'Passed');

    await tab.goto('https://gone.test/');

    await expect.poll(() => switcher.previewedUrls()).toContain('https://gone.test/');
    await page.goto('chrome://version/');
    await page.bringToFront();

    await tab.close();

    await expect.poll(() => switcher.previewedUrls()).not.toContain('https://gone.test/');
});
