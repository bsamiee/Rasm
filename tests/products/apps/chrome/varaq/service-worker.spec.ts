import { writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { expect } from '@playwright/test';
import type { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { SwitcherPage } from '#/switcher-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SESSIONS]

it('selects the previous tab on the first press after its service worker stopped', async ({ extension, switcher }) => {
    await switcher.site('https://alpha.test/', 'Alpha');
    await switcher.site('https://beacon.test/', 'Beacon');
    await switcher.site('https://cedar.test/', 'Cedar');
    await switcher.open();
    await extension.stop();

    const panel = await switcher.press();

    await expect(SwitcherPage.selected(panel)).toHaveText('Cedar');
});

(
    [
        { worker: 'stopped', prepare: (extension: ChromeExtension) => extension.stop() },
        { worker: 'running', prepare: (extension: ChromeExtension) => extension.liveWorker() },
    ] as const
).forEach(({ worker, prepare }) =>
    it(`opens the panel latched on the previous tab on a toolbar press while its service worker is ${worker}`, async ({ page, extension, switcher }) => {
        await switcher.site('https://wake.test/', 'Wake');
        await switcher.open();
        await switcher.act();
        await switcher.dismiss();
        await prepare(extension);

        await extension.act(page);

        const panel = await switcher.panel();
        await expect(panel.locator('.monolith')).toHaveAttribute('data-latched', 'true');
        await expect(SwitcherPage.selected(panel)).toHaveText('Wake');
    }),
);

it('keeps the open panel when a port the session never attached sends Cancel', async ({ switcher }) => {
    await switcher.site('https://atlas.test/', 'Atlas');
    await switcher.open();
    const panel = await switcher.act();

    await panel.evaluate(() => {
        const { promise, resolve } = Promise.withResolvers<void>();
        const port = browser.runtime.connect({ name: 'varaq-switcher' });
        port.onDisconnect.addListener(() => resolve());
        port.postMessage({ _tag: 'Cancel' });
        port.postMessage({ _tag: 'Ready', key: 'unattached' });
        return promise;
    });

    await expect(SwitcherPage.selected(panel)).toHaveText('Atlas');
});

it('steps once per press in visit order when tab switches and presses arrive back to back', async ({ extension, switcher }) => {
    await switcher.site('https://one.test/', 'One');
    await switcher.site('https://two.test/', 'Two');
    await switcher.site('https://three.test/', 'Three');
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
    await extension.command('cycle-forward', switcher.page);
    await expect(SwitcherPage.selected(panel)).toHaveText('Three');
});

it('switches straight to the previous tab without revealing the panel when the modifier is released before it draws', async ({ page, extension, switcher }) => {
    await switcher.site('https://previous.test/', 'Previous');
    await switcher.open();
    const messages = await switcher.hostMessages();
    await page.evaluate(() => {
        const mounted = new MutationObserver(() => {
            if (document.querySelector('varaq-switcher') !== null) {
                mounted.disconnect();
                globalThis.dispatchEvent(new KeyboardEvent('keyup', { key: 'Alt', bubbles: true }));
            }
        });
        mounted.observe(document.documentElement, { childList: true });
    });

    await extension.command('cycle-forward', page);

    await expect.poll(() => switcher.activeUrl()).toBe('https://previous.test/');
    const { sent } = await messages();
    expect(sent).toStrictEqual([expect.objectContaining({ _tag: 'Open', reveal: false }), expect.objectContaining({ _tag: 'Close' })]);
});

// --- [FALLBACKS]

it('switches to the next tab in recent order without drawing the panel when the page holding the shortcut lacks focus', async ({ page, context, switcher }) => {
    await switcher.open();
    const [held] = await switcher.tabs('https://origin.test/');
    const session = await context.newCDPSession(page);
    await session.send('Emulation.setFocusEmulationEnabled', { enabled: false });
    await switcher.site('https://target.test/', 'Target');
    await expect.poll(() => page.evaluate(() => document.hasFocus())).toBe(false);
    const messages = await switcher.hostMessages();

    await switcher.dispatch((dispatch, tab) => dispatch('cycle-forward', tab), held);

    await expect.poll(() => messages().then(({ received }) => received)).toContainEqual(expect.objectContaining({ _tag: 'Blurred' }));
    await expect(switcher.host).toHaveCount(0);
    await expect.poll(() => switcher.activeUrl()).toBe('https://target.test/');
});

(['image/svg+xml', 'application/xml'] as const).forEach((contentType) =>
    it(`switches to the previous tab without drawing the panel from a ${contentType} document`, async ({ page, context, extension, switcher }) => {
        await switcher.site('https://safe.test/', 'Safe');
        await context.route('https://document.test/', (route) => route.fulfill({ contentType, body: '<svg xmlns="http://www.w3.org/2000/svg"><title>Document</title></svg>' }));
        await page.goto('https://document.test/');
        await page.bringToFront();

        await extension.command('cycle-forward', page);

        await expect.poll(() => switcher.activeUrl()).toBe('https://safe.test/');
        await expect(switcher.host).toHaveCount(0);
    }),
);

(['chrome://version/', 'chrome://settings/'] as const).forEach((url) =>
    it(`opens the latched popup listing the other tabs from ${url}, which takes no content script`, async ({ page, switcher }) => {
        await switcher.site('https://open.test/', 'Open');
        await page.goto(url);
        await page.bringToFront();

        const popup = await switcher.popup();

        await expect(popup.locator('.monolith')).toHaveAttribute('data-mode', 'popup');
        await expect(popup.locator('.monolith')).toHaveAttribute('data-latched', 'true');
        await expect(popup.locator('.card-title', { hasText: 'Open' })).toBeVisible();
    }),
);

it('opens the popup inside the command event of a shortcut pressed on a page that takes no content script', async ({ page, context, extension, switcher }) => {
    await page.goto('chrome://version/');
    await page.bringToFront();
    const opened = context.waitForEvent('page');

    const inside = await switcher.dispatch(
        (dispatch, command) =>
            browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([held]) => {
                const openPopup = browser.action.openPopup.bind(browser.action);
                const calls = { during: true, inside: false };
                Reflect.set(browser.action, 'openPopup', (options?: chrome.action.OpenPopupOptions) => {
                    calls.inside ||= calls.during;
                    return openPopup(options);
                });
                const dispatched = dispatch(command, held);
                calls.during = false;
                return dispatched
                    .then(() => calls.inside)
                    .finally(() => {
                        Reflect.set(browser.action, 'openPopup', openPopup);
                    });
            }),
        'cycle-forward',
    );

    expect(inside).toBe(true);
    await expect(await opened).toHaveURL(`chrome-extension://${extension.id}/popup.html`);
});

(
    [
        { fileAccess: false, mode: 'popup', open: (switcher: SwitcherPage) => switcher.popup() },
        { fileAccess: true, mode: 'overlay', open: (switcher: SwitcherPage) => switcher.act() },
    ] as const
).forEach(({ fileAccess, mode, open }) =>
    it(`opens the ${mode} from a file: page while access to file URLs is ${fileAccess ? 'on' : 'off'}`, async ({ page, extension, switcher }, info) => {
        await extension.allowFileAccess(fileAccess);
        await switcher.site('https://open.test/', 'Open');
        const file = info.outputPath('local.html');
        writeFileSync(file, '<!doctype html><title>Local</title>');
        await page.goto(pathToFileURL(file).href);
        await page.bringToFront();

        const opened = await open(switcher);

        await expect(opened.locator('.monolith')).toHaveAttribute('data-mode', mode);
        await expect(opened.locator('.card-title', { hasText: 'Open' })).toBeVisible();
    }),
);

// --- [INCOGNITO]

it('lists no recently closed tab under /c in a split Incognito window', async ({ switcher }) => {
    const incognito = await switcher.incognito();
    const panel = await incognito.act();

    await panel.getByRole('combobox').fill('/c');

    await expect(panel.locator('.empty')).toBeVisible();
});
