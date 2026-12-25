import { expect, type Locator, type Page } from '@playwright/test';
import { builtApp } from '@rasm/testing/built-app';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var shares: (PromiseWithResolvers<void> & { readonly data: ShareData })[];
}

class ToastPage {
    static readonly test = ChromeExtension.test(builtApp(import.meta.resolve('@rasm/mezrab/package.json')).outDir).extend<{ readonly toast: ToastPage }>({ toast: ({ page, extension }, use) => use(new ToastPage(page, extension)) });

    readonly #page: Page;
    readonly #extension: ChromeExtension;
    readonly host: Locator;
    readonly popover: Locator;
    readonly share: Locator;

    constructor(page: Page, extension: ChromeExtension) {
        this.#page = page;
        this.#extension = extension;
        this.host = page.locator('mezrab-toast');
        this.popover = page.getByRole('status');
        this.share = this.popover.getByRole('button');
    }

    // --- [PAGE]

    async open({ url = 'https://page.test/', title = 'Page', body = '<input aria-label="Other"><input aria-label="Draft">' }: { readonly url?: string; readonly title?: string; readonly body?: string } = {}) {
        const { origin } = new URL(url);
        await this.#page.context().route(
            (requested) => requested.origin === origin,
            (route) => route.fulfill({ contentType: 'text/html', body: `<!doctype html><html lang="en"><title>${title}</title>${body}</html>` }),
        );
        await this.#page.goto(url);
    }

    evaluate(run: () => unknown): Promise<unknown> {
        return this.#extension.evaluate(this.#page, `(${run.toString()})()`);
    }

    // --- [TOAST]

    async show() {
        await this.#extension.triggerAction(this.#page);
        await expect(this.popover).toBeVisible();
    }

    async timeout<R>(read: (animations: CSSAnimation[]) => R): Promise<R> {
        await using animations = await this.popover.evaluateHandle((element) => element.getAnimations().filter((animation) => animation instanceof CSSAnimation));
        return await animations.evaluate(read);
    }

    waitForTransitions() {
        return this.popover.evaluate(async (element) => {
            await Promise.allSettled(
                element
                    .getAnimations()
                    .filter((animation) => animation instanceof CSSTransition)
                    .map(({ finished }) => finished),
            );
        });
    }

    // --- [WEB_SHARE]

    async installWebShare(install: () => void) {
        await this.show();
        await this.evaluate(install);
        await this.popover.evaluate((element: HTMLElement) => element.hidePopover());
        await expect(this.host).toHaveCount(0);
    }

    acceptShares() {
        return this.installWebShare(() => {
            globalThis.shares = [];
            navigator.canShare = () => true;
            navigator.share = (data = {}) => {
                const share = { data, ...Promise.withResolvers<void>() };
                globalThis.shares.push(share);
                return share.promise;
            };
        });
    }

    async settleShare(settle: () => void) {
        await expect.poll(() => this.evaluate(() => globalThis.shares.length)).toBe(1);
        await this.evaluate(settle);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToastPage };
