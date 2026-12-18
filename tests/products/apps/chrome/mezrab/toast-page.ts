import { expect, type Locator, type Page } from '@playwright/test';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var shares: (PromiseWithResolvers<void> & { readonly data: ShareData })[];
}

// --- [MODELS] --------------------------------------------------------------------------

class ToastPage {
    static readonly test = ChromeExtension.test.extend<{ readonly toast: ToastPage }>({ toast: ({ page, extension }, use) => use(new ToastPage(page, extension)) });

    readonly #page: Page;
    readonly #extension: ChromeExtension;
    readonly host: Locator;
    readonly surface: Locator;
    readonly share: Locator;

    constructor(page: Page, extension: ChromeExtension) {
        this.#page = page;
        this.#extension = extension;
        this.host = page.locator('mezrab-toast');
        this.surface = page.getByRole('status');
        this.share = this.surface.getByRole('button');
    }

    // --- [PAGE]

    async open({ url = 'https://page.test/', title = 'Page', body = '<input aria-label="Other"><input aria-label="Draft">' }: { readonly url?: string; readonly title?: string; readonly body?: string } = {}) {
        const { origin } = new URL(url);
        await this.#page.context().route(
            (requested) => requested.origin === origin,
            (route) => route.fulfill({ contentType: 'text/html', headers: { 'permissions-policy': 'web-share=()' }, body: `<!doctype html><html lang="en"><title>${title}</title>${body}</html>` }),
        );
        await this.#page.goto(url);
    }

    evaluate(run: () => unknown): Promise<unknown> {
        return this.#extension.evaluate(this.#page, `(${run.toString()})()`);
    }

    // --- [TOAST]

    async show() {
        await this.#extension.act(this.#page);
        await expect(this.surface).toBeVisible();
    }

    hold<R>(read: (animations: CSSAnimation[]) => R): Promise<R> {
        return this.surface.evaluateHandle((element) => element.getAnimations().filter((animation) => animation instanceof CSSAnimation)).then((animations) => animations.evaluate(read));
    }

    settled() {
        return this.surface.evaluate((element) =>
            Promise.allSettled(
                element
                    .getAnimations()
                    .filter((animation) => animation instanceof CSSTransition)
                    .map(({ finished }) => finished),
            ).then(({ length }) => length),
        );
    }

    // --- [WEB_SHARE]

    async installWebShare(install: () => void) {
        await this.show();
        await this.evaluate(install);
        await this.surface.evaluate((element) => {
            if (element instanceof HTMLElement) {
                element.hidePopover();
            }
        });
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
