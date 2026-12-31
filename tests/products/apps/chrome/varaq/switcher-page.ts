import { expect, type Frame, type Locator, type Page } from '@playwright/test';
import { builtApp } from '@rasm/testing/built-app';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { Array, Effect, Formatter, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class SwitcherPage {
    static readonly test = ChromeExtension.test(builtApp(import.meta.resolve('@rasm/varaq/package.json')).outDir).extend<{ readonly switcher: SwitcherPage }>({ switcher: ({ page, extension }, use) => use(new SwitcherPage(page, extension)) });

    readonly page: Page;
    readonly #extension: ChromeExtension;
    readonly host: Locator;

    constructor(page: Page, extension: ChromeExtension) {
        this.page = page;
        this.#extension = extension;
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
        await new SwitcherPage(tab, this.#extension).open({ url, title, body: `<h1>${title}</h1>` });
        return tab;
    }

    tabs(url: string) {
        return this.#extension.startWorker().then((worker) => worker.evaluate((pattern) => browser.tabs.query({ url: pattern }), url));
    }

    openTabs(count: number) {
        return Effect.forEach(Array.range(1, count), (index) => Effect.promise(() => this.openTab(`https://site-${index}.test/`, `Site ${index}`)), { discard: true }).pipe(Effect.runPromise);
    }

    async activeUrl() {
        const worker = await this.#extension.startWorker();
        return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url));
    }

    async previewedUrls() {
        const worker = await this.#extension.startWorker();
        return worker.evaluate(async () => {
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
        });
    }

    dispatch<A>(run: (dispatch: (command: string, tab: chrome.tabs.Tab | undefined) => Promise<unknown>, argument: A) => Promise<unknown>, argument: A) {
        return this.#extension.startWorker().then((worker) => worker.evaluate(`(${run.toString()})((command, tab) => Promise.resolve(Reflect.apply(Reflect.get(browser.commands.onCommand, 'dispatch'), browser.commands.onCommand, [command, tab])), ${Formatter.formatJson(argument)})`));
    }

    async countReveals() {
        await this.#extension.evaluate(
            this.page,
            `(() => {
                const revealed = new Set();
                const watch = (host) => {
                    const popover = browser.dom.openOrClosedShadowRoot(host).querySelector('[popover]');
                    const record = () => (popover.inert ? undefined : revealed.add(host));
                    record();
                    new MutationObserver(record).observe(popover, { attributeFilter: ['inert'] });
                };
                new MutationObserver((records) => records.flatMap(({ addedNodes }) => [...addedNodes]).filter(({ localName }) => localName === 'varaq-switcher').forEach(watch)).observe(document.documentElement, { childList: true, subtree: true });
                Object.assign(globalThis, { revealed });
            })()`,
        );
        return () => this.#extension.evaluate(this.page, 'globalThis.revealed.size');
    }

    async openIncognito() {
        const { page, extension } = await this.#extension.openIncognito();
        const incognito = new SwitcherPage(page, extension);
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

    waitForReveal() {
        return expect
            .poll(() => this.#extension.evaluate(this.page, "[...document.querySelectorAll('varaq-switcher')].flatMap((host) => browser.dom.openOrClosedShadowRoot(host).querySelector('[popover]').getAnimations({ subtree: true })).length"), 'the reveal, before whose end Chromium sends clicks to the page')
            .toBe(0);
    }

    async dismiss() {
        const panel = await this.panel();
        await panel.locator('.query-input').evaluate((field) => {
            requestAnimationFrame(() => {
                field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true, composed: true }));
            });
        });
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
