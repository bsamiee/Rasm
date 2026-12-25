import { expect, type Frame, type Locator, type Page, type Worker } from '@playwright/test';
import { builtApp } from '@rasm/testing/built-app';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { Formatter, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class SwitcherPage {
    static readonly test = ChromeExtension.test(builtApp(import.meta.resolve('@rasm/varaq/package.json')).outDir).extend<{ readonly switcher: SwitcherPage }>({ switcher: ({ page, extension }, use) => use(new SwitcherPage(page, extension)) });

    readonly page: Page;
    readonly #extension: ChromeExtension;
    readonly #incognitoWorker: Worker | undefined;
    readonly host: Locator;

    constructor(page: Page, extension: ChromeExtension, incognitoWorker?: Worker) {
        this.page = page;
        this.#extension = extension;
        this.#incognitoWorker = incognitoWorker;
        this.host = page.locator('varaq-switcher');
    }

    // --- [TABS]

    async open({ url = 'https://origin.test/', title = 'Origin', body = '<input aria-label="Input">', headers = {} }: { readonly url?: string; readonly title?: string; readonly body?: string; readonly headers?: Record<string, string> } = {}) {
        await this.page.context().route(url, (route) => route.fulfill({ contentType: 'text/html; charset=utf-8', headers, body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title>${body}</html>` }));
        await this.page.goto(url);
        await this.page.bringToFront();
    }

    async openTab(url: string, title: string) {
        const tab = await this.page.context().newPage();
        await new SwitcherPage(tab, this.#extension, this.#incognitoWorker).open({ url, title, body: `<h1>${title}</h1>` });
        return tab;
    }

    async #worker() {
        return this.#incognitoWorker ?? this.#extension.startWorker();
    }

    tabs(url: string) {
        return this.#worker().then((worker) => worker.evaluate((pattern) => browser.tabs.query({ url: pattern }), url));
    }

    async activeUrl() {
        const worker = await this.#worker();
        return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url));
    }

    dispatch<A>(run: (dispatch: (command: string, tab: chrome.tabs.Tab | undefined) => Promise<unknown>, argument: A) => Promise<unknown>, argument: A) {
        return this.#worker().then((worker) => worker.evaluate(`(${run.toString()})((command, tab) => Promise.resolve(Reflect.apply(Reflect.get(browser.commands.onCommand, 'dispatch'), browser.commands.onCommand, [command, tab])), ${Formatter.formatJson(argument)})`));
    }

    async contentScriptMessages() {
        const worker = await this.#worker();
        const sent = await worker.evaluateHandle(() => {
            const messages = new Set<unknown>();
            browser.runtime.onConnect.addListener((port) => {
                const post = port.postMessage.bind(port);
                Reflect.set(port, 'postMessage', (message: unknown) => {
                    if (port.sender?.frameId === 0) {
                        messages.add(message);
                    }
                    post(message);
                });
            });
            return messages;
        });
        return () => sent.evaluate((messages) => [...messages]);
    }

    async openIncognito() {
        const context = this.page.context();
        const worker = await this.#extension.reload({ enableInIncognito: true });
        const [tab, incognitoWorker] = await Promise.all([context.waitForEvent('page'), context.waitForEvent('serviceworker', (candidate) => new URL(candidate.url()).host === this.#extension.id && candidate !== worker), worker.evaluate(() => browser.windows.create({ incognito: true, url: 'about:blank' }))]);
        await incognitoWorker.evaluate(() => browser.windows.getLastFocused().then(({ id }) => browser.windows.update(id ?? browser.windows.WINDOW_ID_NONE, { focused: true })));
        const incognito = new SwitcherPage(tab, this.#extension, incognitoWorker);
        await incognito.open();
        return incognito;
    }

    // --- [PANEL]

    async panel(): Promise<Frame> {
        const isPanel = (frame: Frame) => frame.url().startsWith(`chrome-extension://${this.#extension.id}/switcher/page.html`);
        const frame = this.page.frames().find(isPanel) ?? (await this.page.waitForEvent('framenavigated', isPanel));
        await expect(frame.locator('.panel')).toHaveAttribute('data-ready', 'true');
        return frame;
    }

    async pressShortcut(command = 'cycle-forward') {
        await this.#extension.dispatchCommand(command, this.page);
        const panel = await this.panel();
        await expect(panel.locator('.query-input')).toBeFocused();
        return panel;
    }

    async triggerAction() {
        await this.#extension.triggerAction(this.page);
        return this.panel();
    }

    openPopup(press = () => this.#extension.triggerAction(this.page)) {
        return Promise.all([this.page.context().waitForEvent('page'), press()]).then(([popup]) => popup);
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

    static overPreviews(panel: Frame) {
        return panel
            .locator('.card')
            .evaluateAll((cards) => cards.flatMap(({ id }) => ['title', 'host'].map((part) => ({ rule: 'color-contrast', outcome: 'incomplete', target: `#${CSS.escape(id)} > .card-caption > .card-text > .card-${part}`, reasons: ["Element's background color could not be determined due to a pseudo element"] }))));
    }

    glass() {
        return this.#extension
            .evaluate(
                this.page,
                "(() => { const style = getComputedStyle(browser.dom.openOrClosedShadowRoot(document.querySelector('varaq-switcher')).querySelector(':popover-open'), '::before'); return { backgroundColor: style.backgroundColor, backgroundImage: style.backgroundImage, backdropFilter: style.backdropFilter, borderStyle: style.borderTopStyle }; })()",
            )
            .then(decodeGlass);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGlass = Schema.decodeUnknownPromise(Schema.Struct({ backgroundColor: Schema.String, backgroundImage: Schema.String, backdropFilter: Schema.String, borderStyle: Schema.String }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherPage };
