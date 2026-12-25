import { writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { expect, type Page } from '@playwright/test';
import type { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { SwitcherPage } from '#/switcher-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SESSIONS]

it('selects the previous tab on the first press after its service worker stopped', async ({ extension, switcher }) => {
    await switcher.openTab('https://alpha.test/', 'Alpha');
    await switcher.openTab('https://beacon.test/', 'Beacon');
    await switcher.openTab('https://cedar.test/', 'Cedar');
    await switcher.open();
    const worker = await extension.startWorker();
    const [hostTab] = await switcher.tabs('https://origin.test/');
    await expect.poll(() => worker.evaluate(() => browser.storage.session.get('recent')), 'the last visit written down, which Chrome gives a worker 30 idle seconds for').toHaveProperty('recent.visited.0', hostTab?.id);
    await extension.stopWorker();

    const panel = await switcher.pressShortcut();

    await expect(SwitcherPage.selected(panel)).toHaveText('Cedar');
});

(
    [
        { when: 'after its service worker stopped', prepare: ({ extension }: { readonly extension: ChromeExtension }) => extension.stopWorker() },
        { when: 'while its service worker runs', prepare: ({ extension }: { readonly extension: ChromeExtension }) => extension.startWorker() },
        { when: 'after the page loads again', prepare: ({ page }: { readonly page: Page }) => page.reload() },
    ] as const
).forEach(({ when, prepare }) =>
    it(`opens the panel latched on the previous tab on a toolbar press ${when}`, async ({ page, extension, switcher }) => {
        await switcher.openTab('https://wake.test/', 'Wake');
        await switcher.open();
        await switcher.triggerAction();
        await switcher.dismiss();
        await prepare({ page, extension });

        await extension.triggerAction(page);

        const panel = await switcher.panel();
        await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'true');
        await expect(SwitcherPage.selected(panel)).toHaveText('Wake');
    }),
);

it('keeps the open panel when a page connects under a key no press gave out', async ({ switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.open();
    const panel = await switcher.triggerAction();

    await panel.evaluate(() => {
        const { promise, resolve } = Promise.withResolvers<void>();
        browser.runtime.connect({ name: 'unattached' }).onDisconnect.addListener(() => resolve());
        return promise;
    });

    await expect(SwitcherPage.selected(panel)).toHaveText('Atlas');
});

it('steps once per press in visit order when tab switches and presses arrive back to back', async ({ extension, switcher }) => {
    await switcher.openTab('https://one.test/', 'One');
    await switcher.openTab('https://two.test/', 'Two');
    await switcher.openTab('https://three.test/', 'Three');
    await switcher.open();

    await switcher.dispatch(
        async (dispatch, visited) => {
            const open = await browser.tabs.query({});
            const switched = await Promise.all(visited.map((url) => browser.tabs.update(open.find((tab) => tab.url === url)?.id ?? browser.tabs.TAB_ID_NONE, { active: true })));
            return Promise.all([dispatch('cycle-forward', switched.at(-1)), dispatch('cycle-forward', switched.at(-1))]);
        },
        ['https://one.test/', 'https://two.test/', 'https://origin.test/'],
    );

    const panel = await switcher.panel();
    await expect(SwitcherPage.titles(panel)).toHaveText(['Origin', 'Two', 'One', 'Three']);
    await expect(SwitcherPage.selected(panel)).toHaveText('One');
    await extension.dispatchCommand('cycle-forward', switcher.page);
    await expect(SwitcherPage.selected(panel)).toHaveText('Three');
});

it('switches straight to the previous tab without revealing the panel when the modifier is released before it draws', async ({ page, extension, switcher }) => {
    await switcher.openTab('https://previous.test/', 'Previous');
    await switcher.open();
    const messages = await switcher.contentScriptMessages();
    await switcher.pressShortcut();
    await switcher.dismiss();
    const reveal = expect.objectContaining({ _tag: 'Reveal' });
    expect(await messages()).toContainEqual(reveal);
    const slow = await messages();
    await page.evaluate(() => {
        const mounted = new MutationObserver(() => {
            if (document.querySelector('varaq-switcher') !== null) {
                mounted.disconnect();
                globalThis.dispatchEvent(new KeyboardEvent('keyup', { key: 'Alt', bubbles: true }));
            }
        });
        mounted.observe(document.documentElement, { childList: true });
    });

    await extension.dispatchCommand('cycle-forward', page);

    await expect.poll(() => switcher.activeUrl()).toBe('https://previous.test/');
    const sent = await messages();
    expect(sent.slice(slow.length)).not.toContainEqual(reveal);
});

// --- [FALLBACKS]

it('switches at once, without drawing the panel, when the page holding the shortcut lacks focus', async ({ page, context, switcher }) => {
    await switcher.open();
    const [originTab] = await switcher.tabs('https://origin.test/');
    const session = await context.newCDPSession(page);
    await session.send('Emulation.setFocusEmulationEnabled', { enabled: false });
    await switcher.openTab('https://latest.test/', 'Latest');
    await expect.poll(() => page.evaluate(() => document.hasFocus())).toBe(false);

    await switcher.dispatch((dispatch, tab) => dispatch('cycle-backward', tab), originTab);

    await expect.poll(() => switcher.activeUrl(), 'the tab Chromium started with, last in recent order').toBe('about:blank');
    await expect(switcher.host).toHaveCount(0);
});

(['image/svg+xml', 'application/xml'] as const).forEach((contentType) =>
    it(`switches to the previous tab without drawing the panel from a ${contentType} document`, async ({ page, context, extension, switcher }) => {
        await switcher.openTab('https://safe.test/', 'Safe');
        await context.route('https://document.test/', (route) => route.fulfill({ contentType, body: '<svg xmlns="http://www.w3.org/2000/svg"><title>Document</title></svg>' }));
        await page.goto('https://document.test/');
        await page.bringToFront();

        await extension.dispatchCommand('cycle-forward', page);

        await expect.poll(() => switcher.activeUrl()).toBe('https://safe.test/');
        await expect(switcher.host).toHaveCount(0);
    }),
);

(
    [
        { trigger: 'the toolbar button', press: (extension: ChromeExtension, page: Page) => extension.triggerAction(page) },
        { trigger: 'the shortcut', press: (extension: ChromeExtension, page: Page) => extension.dispatchCommand('cycle-forward', page) },
    ] as const
).forEach(({ trigger, press }) =>
    it(`opens the latched popup listing the other tabs on ${trigger} over a page Chrome keeps from extensions`, async ({ page, extension, switcher }) => {
        await switcher.openTab('https://open.test/', 'Open');
        await page.goto('chrome://version/');
        await page.bringToFront();

        const popup = await switcher.openPopup(() => press(extension, page));

        await expect(popup.locator('.panel')).toHaveAttribute('data-overlay', 'false');
        await expect(popup.locator('.panel')).toHaveAttribute('data-latched', 'true');
        await expect(popup.locator('.card-title', { hasText: 'Open' })).toBeVisible();
    }),
);

it('opens the panel on the first press over a file: page after its service worker stopped', async ({ page, extension, switcher }, info) => {
    await extension.allowFileAccess(true);
    await switcher.openTab('https://open.test/', 'Open');
    const file = info.outputPath('local.html');
    writeFileSync(file, '<!doctype html><title>Local</title>');
    await page.goto(pathToFileURL(file).href);
    await extension.stopWorker();

    const panel = await switcher.pressShortcut();

    await expect(SwitcherPage.selected(panel)).toHaveText('Open');
});

// --- [INCOGNITO]

it('lists no recently closed tab under /c in a split Incognito window', async ({ switcher }) => {
    const incognito = await switcher.openIncognito();
    const panel = await incognito.triggerAction();

    await panel.getByRole('combobox').fill('/c');

    await expect(panel.locator('.empty')).toBeVisible();
});
