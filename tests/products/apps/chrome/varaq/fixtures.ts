import { expect, type Frame, type Page } from '@playwright/test';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'https://origin.test';
const PEER = 'https://peer.test';

// --- [MODELS] --------------------------------------------------------------------------

const decodeMonolith = Schema.decodeUnknownSync(Schema.Struct({ backgroundColor: Schema.String, backdropFilter: Schema.String, borderStyle: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const html = (title: string, body: string, headers: Readonly<Record<string, string>> = {}) => ({ contentType: 'text/html; charset=utf-8', headers: { 'cache-control': 'no-store', ...headers }, body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><body>${body}</body></html>` });

const PAGES = new Map([
    ['/', html('Origin', '<main><h1>Origin</h1><input id="input" aria-label="Input"></main>')],
    ['/csp-strict', html('Strict CSP', '<p>Strict CSP document</p>', { 'content-security-policy': "default-src 'none'" })],
    ['/cross-origin-frame', html('Cross-Origin Frame', `<input id="outer-input" aria-label="Outer"><iframe id="cross-origin" title="Cross-origin subframe" src="${PEER}/frame-inner" width="480" height="240"></iframe>`)],
    ['/frame-inner', html('Inner Frame', '<input id="inner-input" aria-label="Inner"><button id="inner-button" type="button">Focus</button>')],
    ['/svg', { contentType: 'image/svg+xml; charset=utf-8', headers: { 'cache-control': 'no-store' }, body: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><circle cx="60" cy="60" r="48" fill="#9580ff"/></svg>' }],
    ['/xml', { contentType: 'application/xml; charset=utf-8', headers: { 'cache-control': 'no-store' }, body: '<?xml version="1.0" encoding="UTF-8"?><document><title>XML Document</title><item>Content</item></document>' }],
    [
        '/hostile-css',
        html('Hostile CSS', '<style>* { all: unset !important; font-size: 5px !important; line-height: 0.5 !important; letter-spacing: 8px !important; z-index: 2147483647 !important; } html { font-size: 40px !important; visibility: hidden !important; text-transform: uppercase !important; }</style><p>Hostile CSS</p>'),
    ],
    [
        '/hostile-keys',
        html(
            'Hostile Keys',
            '<input id="hostile-input" aria-label="Hostile"><script>const block = (event) => { event.stopImmediatePropagation(); event.preventDefault(); document.body.dataset.blocked = event.key; }; window.addEventListener("keydown", block, { capture: true }); window.addEventListener("keyup", block, { capture: true });</script>',
        ),
    ],
    ['/permissions-no-kb', html('No Keyboard Map', '<p>Keyboard map disabled</p>', { 'permissions-policy': 'keyboard-map=()' })],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = ChromeExtension.test.extend<{
    readonly origins: { readonly url: (path: string) => string };
    readonly hostTraffic: () => Promise<() => Promise<{ readonly sent: readonly unknown[]; readonly received: readonly unknown[] }>>;
    readonly openSite: (url: string, title: string) => Promise<Page>;
    readonly waitOverlay: (page: Page) => Promise<Frame>;
    readonly actionPopup: () => Promise<string>;
    readonly openOverlay: (page: Page, trigger?: 'command' | 'action') => Promise<Frame>;
    readonly openPopup: (page: Page) => Promise<Page>;
    readonly waitClosed: (page: Page) => Promise<void>;
    readonly dismissOverlay: (page: Page) => Promise<void>;
    readonly activeTabUrl: () => Promise<string | undefined>;
    readonly monolith: (page: Page) => Promise<ReturnType<typeof decodeMonolith>>;
}>({
    origins: ({ context }, use) =>
        context
            .route(
                ({ origin }) => origin === ORIGIN || origin === PEER,
                (route) => route.fulfill(PAGES.get(new URL(route.request().url()).pathname) ?? { status: 204 }),
            )
            .then(() => use({ url: (path) => new URL(path, ORIGIN).href })),
    hostTraffic: ({ extension }, use) =>
        use(async () => {
            const worker = await extension.liveWorker();
            const ports = await worker.evaluateHandle(() => {
                const sent = new Set<unknown>();
                const received = new Set<unknown>();
                const connect = browser.tabs.connect.bind(browser.tabs);
                Reflect.set(browser.tabs, 'connect', (tabId: number, info?: chrome.tabs.ConnectInfo) => {
                    const port = connect(tabId, info);
                    const post = port.postMessage.bind(port);
                    port.onMessage.addListener((message: unknown) => {
                        received.add(message);
                    });
                    Reflect.set(port, 'postMessage', (message: unknown) => {
                        sent.add(message);
                        post(message);
                    });
                    return port;
                });
                return { sent, received };
            });
            return () => ports.evaluate(({ sent, received }) => ({ sent: [...sent], received: [...received] }));
        }),
    openSite: ({ context }, use) =>
        use(async (url, title) => {
            await context.route(url, (route) => route.fulfill(html(title, `<main><h1>${title}</h1></main>`)));
            const tab = await context.newPage();
            await tab.goto(url);
            await tab.bringToFront();
            return tab;
        }),
    waitOverlay: ({ extension }, use) =>
        use(async (page) => {
            const isSwitcher = (frame: Frame) => frame.url().startsWith(`chrome-extension://${extension.id}/switcher/page.html`);
            const frame = page.frames().find(isSwitcher) ?? (await page.waitForEvent('framenavigated', isSwitcher));
            await expect(frame.locator('.monolith')).toHaveAttribute('data-ready', 'true');
            return frame;
        }),
    actionPopup: ({ extension }, use) =>
        use(async () => {
            const worker = await extension.liveWorker();
            return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => browser.action.getPopup({ tabId: tab?.id })));
        }),
    openOverlay: ({ extension, waitOverlay, actionPopup }, use) =>
        use(async (page, trigger = 'command') => {
            await (trigger === 'action'
                ? expect
                      .poll(actionPopup)
                      .toBe('')
                      .then(() => extension.act(page))
                : extension.command('cycle-forward', page));
            const frame = await waitOverlay(page);
            await expect(frame.locator('.query-input')).toBeFocused();
            return frame;
        }),
    openPopup: ({ extension, actionPopup }, use) =>
        use((page) =>
            expect
                .poll(actionPopup)
                .toBe(`chrome-extension://${extension.id}/popup.html`)
                .then(() => extension.popup(page)),
        ),
    waitClosed: ({}, use) => use((page) => expect(page.locator('varaq-switcher')).toHaveCount(0)),
    dismissOverlay: ({ waitOverlay, waitClosed }, use) =>
        use(async (page) => {
            const panel = await waitOverlay(page);
            await panel.locator('.query-input').dispatchEvent('keydown', { key: 'Escape' });
            await waitClosed(page);
        }),
    activeTabUrl: ({ extension }, use) =>
        use(async () => {
            const worker = await extension.liveWorker();
            return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url));
        }),
    monolith: ({ extension }, use) =>
        use((page) =>
            extension
                .evaluate(
                    page,
                    "(() => { const host = document.querySelector('varaq-switcher'); const popover = (host && browser.dom.openOrClosedShadowRoot(host))?.querySelector(':popover-open'); const style = popover && getComputedStyle(popover, '::before'); return style && { backgroundColor: style.backgroundColor, backdropFilter: style.backdropFilter, borderStyle: style.borderTopStyle }; })()",
                )
                .then(decodeMonolith),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
