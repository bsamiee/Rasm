import { expect, type Frame, type Locator, type Page, type Worker } from '@playwright/test';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { Formatter, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class SwitcherPage {
    static readonly test = ChromeExtension.test.extend<{ readonly switcher: SwitcherPage }>({ switcher: ({ page, extension }, use) => use(new SwitcherPage(page, extension)) });

    readonly page: Page;
    readonly #extension: ChromeExtension;
    readonly #split: Worker | undefined;
    readonly host: Locator;

    constructor(page: Page, extension: ChromeExtension, split?: Worker) {
        this.page = page;
        this.#extension = extension;
        this.#split = split;
        this.host = page.locator('varaq-switcher');
    }

    // --- [TABS]

    async open({ url = 'https://origin.test/', title = 'Origin', body = '<input aria-label="Input">', headers = {} }: { readonly url?: string; readonly title?: string; readonly body?: string; readonly headers?: Record<string, string> } = {}) {
        await this.page.context().route(url, (route) => route.fulfill({ contentType: 'text/html; charset=utf-8', headers, body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title>${body}</html>` }));
        await this.page.goto(url);
        await this.page.bringToFront();
    }

    async site(url: string, title: string) {
        const tab = await this.page.context().newPage();
        await new SwitcherPage(tab, this.#extension, this.#split).open({ url, title, body: `<h1>${title}</h1>` });
        return tab;
    }

    async #worker() {
        return this.#split ?? this.#extension.liveWorker();
    }

    tabs(url: string) {
        return this.#worker().then((worker) => worker.evaluate((pattern) => browser.tabs.query({ url: pattern }), url));
    }

    async activeUrl() {
        const worker = await this.#worker();
        return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url));
    }

    async popupPath() {
        const worker = await this.#worker();
        return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => browser.action.getPopup({ tabId: tab?.id })));
    }

    dispatch<A>(run: (dispatch: (command: string, tab: chrome.tabs.Tab | undefined) => Promise<unknown>, argument: A) => Promise<unknown>, argument: A) {
        return this.#worker().then((worker) => worker.evaluate(`(${run.toString()})((command, tab) => Promise.resolve(Reflect.apply(Reflect.get(browser.commands.onCommand, 'dispatch'), browser.commands.onCommand, [command, tab])), ${Formatter.formatJson(argument)})`));
    }

    async hostMessages() {
        const worker = await this.#worker();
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
    }

    async incognito() {
        const context = this.page.context();
        const worker = await this.#extension.reload({ enableInIncognito: true });
        const [tab, split] = await Promise.all([context.waitForEvent('page'), context.waitForEvent('serviceworker', (candidate) => new URL(candidate.url()).host === this.#extension.id && candidate !== worker), worker.evaluate(() => browser.windows.create({ incognito: true, url: 'about:blank' }))]);
        await split.evaluate(() => browser.windows.getLastFocused().then(({ id }) => browser.windows.update(id ?? browser.windows.WINDOW_ID_NONE, { focused: true })));
        const incognito = new SwitcherPage(tab, this.#extension, split);
        await incognito.open();
        return incognito;
    }

    // --- [PANEL]

    async panel(): Promise<Frame> {
        const drawn = (frame: Frame) => frame.url().startsWith(`chrome-extension://${this.#extension.id}/switcher/page.html`);
        const frame = this.page.frames().find(drawn) ?? (await this.page.waitForEvent('framenavigated', drawn));
        await expect(frame.locator('.monolith')).toHaveAttribute('data-ready', 'true');
        return frame;
    }

    async press(command = 'cycle-forward') {
        await this.#extension.command(command, this.page);
        const panel = await this.panel();
        await expect(panel.locator('.query-input')).toBeFocused();
        return panel;
    }

    async act() {
        await expect.poll(() => this.popupPath()).toBe('');
        await this.#extension.act(this.page);
        return this.panel();
    }

    async popup() {
        await expect.poll(() => this.popupPath()).toBe(`chrome-extension://${this.#extension.id}/popup.html`);
        return this.#extension.popup(this.page);
    }

    async dismiss() {
        const panel = await this.panel();
        await panel.locator('.query-input').dispatchEvent('keydown', { key: 'Escape' });
        await expect(this.host).toHaveCount(0);
    }

    static selected(panel: Frame) {
        return panel.locator('.card[aria-selected="true"] .card-title');
    }

    static titles(panel: Frame) {
        return panel.locator('.card-title').filter({ hasNotText: 'about:blank' });
    }

    glass() {
        return this.#extension
            .evaluate(
                this.page,
                "(() => { const style = getComputedStyle(browser.dom.openOrClosedShadowRoot(document.querySelector('varaq-switcher')).querySelector(':popover-open'), '::before'); return { backgroundColor: style.backgroundColor, backdropFilter: style.backdropFilter, borderStyle: style.borderTopStyle }; })()",
            )
            .then(decodeGlass);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGlass = Schema.decodeUnknownPromise(Schema.Struct({ backgroundColor: Schema.String, backdropFilter: Schema.String, borderStyle: Schema.String }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherPage };
