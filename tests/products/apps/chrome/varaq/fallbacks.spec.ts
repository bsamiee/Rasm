import { writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { expect, type Page } from '@playwright/test';
import { Effect } from 'effect';
import { it } from '#/fixtures';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pressEscape = async (target: Page, waitClosed: (page: Page) => Promise<void>) => {
    const esc = target.keyboard.down('Escape').catch(() => undefined);
    await waitClosed(target);
    await Promise.race([esc, Promise.resolve()]);
    await target.keyboard.up('Escape').catch(() => undefined);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('falls back to direct MRU switch without mounting overlay when host document lacks focus', async ({ context, page, fixtures, extension, openSite }) => {
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const worker = await extension.liveWorker();
    const firstTabId = await worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.id ?? -1));
    const cdp = await context.newCDPSession(page);
    await cdp.send('Emulation.setFocusEmulationEnabled', { enabled: false });
    await openSite('https://mru-target.example/', 'MRU Target');

    await expect.poll(() => page.evaluate(() => document.hasFocus())).toBe(false);
    await extension.messages.watch();
    await extension.messages.clear();

    await worker.evaluate(async (tabId) => {
        const tab = await browser.tabs.get(tabId);
        const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
        if (typeof dispatch === 'function') {
            Reflect.apply(dispatch, browser.commands.onCommand, ['cycle-forward', tab]);
        }
    }, firstTabId);

    await extension.messages.waitFor({ kind: 'port-in', channel: 'varaq-host', tag: 'Blurred' });
    await expect(page.locator('varaq-switcher')).toHaveCount(0);
    await expect.poll(() => worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url ?? ''))).toBe('https://mru-target.example/');
    await cdp.detach();
});

it('invokes browser.action.openPopup synchronously on tick 0 for restricted chrome://, Web Store, and file:// tabs', async ({ context, page, extension, openSite, openOverlay, waitClosed }, info) => {
    await openSite('https://open-peer.example/', 'Open Peer');
    await page.goto('chrome://version/');
    await page.bringToFront();

    const popup = await extension.popup(page);
    await expect(popup.locator('.monolith')).toHaveAttribute('data-mode', 'popup');
    await expect(popup.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await expect(popup.locator('.card-title', { hasText: 'Open Peer' })).toBeVisible();
    await popup.close();

    const worker = await extension.liveWorker();
    const syncPopup = context.waitForEvent('page');
    const tickZero = await worker.evaluate(async () => {
        const [tab] = await browser.tabs.query({ active: true, lastFocusedWindow: true });
        const original = browser.action.openPopup.bind(browser.action);
        const tracked = { inTick: false, calledSync: false };
        Reflect.set(browser.action, 'openPopup', (options?: chrome.action.OpenPopupOptions) => {
            if (tracked.inTick) {
                tracked.calledSync = true;
            }
            return original(options);
        });
        try {
            const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
            tracked.inTick = true;
            if (typeof dispatch === 'function') {
                Reflect.apply(dispatch, browser.commands.onCommand, ['cycle-forward', tab]);
            }
            tracked.inTick = false;
            return tracked.calledSync;
        } finally {
            Reflect.set(browser.action, 'openPopup', original);
        }
    });
    expect(tickZero, 'browser.action.openPopup must be invoked synchronously on tick 0 inside commands.onCommand').toBe(true);
    const tickPopup = await syncPopup;
    await tickPopup.waitForLoadState('load');
    expect(tickPopup.url()).toMatch(/\/popup\.html$/u);
    await tickPopup.close();

    await context.route('https://chromewebstore.google.com/**', (route) => route.fulfill({ contentType: 'text/html; charset=utf-8', body: '<!doctype html><html lang="en"><title>Web Store Probe</title><body><p>Store</p></body></html>' }));
    await page.goto('https://chromewebstore.google.com/detail/varaq-probe');
    await page.bringToFront();
    await expect.poll(() => worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => (tab?.id === undefined ? '' : browser.action.getPopup({ tabId: tab.id }))))).toBe('popup.html');
    const storePopup = await extension.popup(page);
    await expect(storePopup.locator('.monolith')).toHaveAttribute('data-mode', 'popup');
    await expect(storePopup.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await storePopup.close();

    const file = info.outputPath('restricted.html');
    writeFileSync(file, '<!doctype html><title>Local Restricted</title><p>Local</p>');
    const fileAllowed = await worker.evaluate(() => browser.extension.isAllowedFileSchemeAccess());
    await page.goto(pathToFileURL(file).href);
    await page.bringToFront();
    await expect.poll(() => worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => (tab?.id === undefined ? 'missing' : browser.action.getPopup({ tabId: tab.id }))))).toBe(fileAllowed ? '' : 'popup.html');
    if (fileAllowed) {
        const panel = await openOverlay(page, 'action');
        await expect(panel.locator('.card-title', { hasText: 'Open Peer' })).toBeVisible();
        await pressEscape(page, waitClosed);
        return;
    }
    const filePopup = await extension.popup(page);
    await expect(filePopup.locator('.monolith')).toHaveAttribute('data-mode', 'popup');
    await expect(filePopup.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await filePopup.close();
});

it('falls back cleanly on /svg and /xml documents and mounts cleanly over /csp-strict, /hostile-css, /hostile-keys, and /permissions-no-kb', async ({ page, fixtures, extension, openSite, openOverlay, waitClosed, activeTabUrl }) => {
    await openSite('https://safe.example/', 'Safe Landing');

    await Effect.forEach(
        ['/svg', '/xml'] as const,
        (path) =>
            Effect.gen(function* () {
                yield* Effect.promise(() => page.goto(fixtures.url(path)));
                yield* Effect.promise(() => page.bringToFront());
                yield* Effect.promise(() => extension.command('cycle-forward', page));
                yield* Effect.promise(() => expect.poll(activeTabUrl).toBe('https://safe.example/'));
                yield* Effect.promise(() => expect(page.locator('varaq-switcher')).toHaveCount(0));
            }),
        { discard: true },
    ).pipe(Effect.runPromise);

    await page.goto(fixtures.url('/csp-strict'));
    await page.bringToFront();
    const cspPanel = await openOverlay(page, 'action');
    await expect(cspPanel.locator('.card-title', { hasText: 'Safe Landing' })).toBeVisible();
    await pressEscape(page, waitClosed);

    await page.goto(fixtures.url('/hostile-css'));
    await page.bringToFront();
    const cssPanel = await openOverlay(page, 'action');
    const cssBox = await cssPanel.locator('.monolith').boundingBox();
    expect(cssBox?.width ?? 0).toBeGreaterThan(300);
    expect(cssBox?.height ?? 0).toBeGreaterThan(150);
    await pressEscape(page, waitClosed);

    await page.goto(fixtures.url('/hostile-keys'));
    await page.bringToFront();
    const keysPanel = await openOverlay(page);
    await page.keyboard.type('safe');
    await expect(keysPanel.locator('.query-input')).toHaveValue('safe');
    await pressEscape(page, waitClosed);

    await page.goto(fixtures.url('/permissions-no-kb'));
    await page.bringToFront();
    const noKbPanel = await openOverlay(page);
    await page.keyboard.type('s');
    await expect(noKbPanel.locator('.monolith')).toHaveAttribute('data-latched', 'true');
    await expect(noKbPanel.locator('.query-input')).toHaveValue('s');
    await pressEscape(page, waitClosed);
});

it('sets data-incognito and tolerates unavailable sessions in split Incognito', async ({ context, fixtures, extension, waitClosed }) => {
    const worker = await extension.reload({ enableInIncognito: true });
    const incogWorkerPromise = context.waitForEvent('serviceworker', (candidate) => new URL(candidate.url()).host === extension.id && candidate !== worker);
    const opened = context.waitForEvent('page');
    await worker.evaluate((url) => browser.windows.create({ incognito: true, url }), fixtures.url('/'));
    const [incognito, incognitoWorker] = await Promise.all([opened, incogWorkerPromise]);
    await incognito.waitForLoadState('load');
    const winId = await incognitoWorker.evaluate(() => browser.windows.getLastFocused().then((win) => win.id ?? -1));
    await incognitoWorker.evaluate((id) => (id === -1 ? undefined : browser.windows.update(id, { focused: true })), winId);
    await incognito.bringToFront();
    await expect.poll(() => incognitoWorker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => (tab?.id === undefined ? 'missing' : browser.action.getPopup({ tabId: tab.id }))))).toBe('');

    await extension.act(incognito);
    const switcherUrl = `chrome-extension://${extension.id}/switcher/page.html`;
    await expect.poll(() => incognito.frames().some((frame) => frame.url().startsWith(switcherUrl))).toBe(true);
    const panel = incognito.frames().find((frame) => frame.url().startsWith(switcherUrl));
    expect(panel).toBeDefined();
    if (panel !== undefined) {
        await expect(panel.locator('.monolith')).toHaveAttribute('data-ready', 'true');
        await panel.locator('.query-input').click();
        expect(await panel.evaluate(() => document.hasFocus())).toBe(true);
        await expect(panel.locator('html')).toHaveAttribute('data-incognito', '');
        expect(await extension.evaluate(incognito, "(() => { const host = document.querySelector('varaq-switcher'); const root = host && browser.dom.openOrClosedShadowRoot(host); return root?.querySelector('[popover]')?.hasAttribute('data-incognito') ?? false; })()")).toBe(true);
        await incognito.keyboard.type('/c');
        await expect(panel.locator('.empty')).toBeVisible();
    }
    await pressEscape(incognito, waitClosed);
    await incognito.close();
});
