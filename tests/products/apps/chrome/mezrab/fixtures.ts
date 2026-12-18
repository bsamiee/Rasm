import { expect, type Locator, type Page } from '@playwright/test';
import { ChromeExtension } from '@rasm/testing/playwright/extension/chrome-extension';
import { PageActions } from '@rasm/testing/playwright/extension/page-actions';
import { Effect, Exit, Formatter, Scope } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STUB = {
    offered: 'globalThis.shares = []; globalThis.pending = []; navigator.canShare = () => true; navigator.share = (data) => new Promise((resolve, reject) => { globalThis.shares.push(data); globalThis.pending.push({ resolve, reject }); });',
    matched: 'globalThis.shares = []; navigator.canShare = (data) => data.url === location.href && data.title === document.title; navigator.share = (data) => new Promise(() => globalThis.shares.push(data));',
    refused: 'globalThis.shares = []; navigator.canShare = () => false; navigator.share = (data) => new Promise(() => globalThis.shares.push(data));',
    missing: 'delete Navigator.prototype.share; delete Navigator.prototype.canShare;',
    unshareable: 'navigator.canShare = () => true; delete Navigator.prototype.share;',
} as const;

const SETTLE = { resolved: 'globalThis.pending.at(-1).resolve()', rejected: "globalThis.pending.at(-1).reject(new DOMException('Share canceled', 'AbortError'))" } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isolate = ({ page, extension }: { readonly page: Page; readonly extension: ChromeExtension }, expression: string) =>
    Effect.all([Effect.promise(() => PageActions.act(extension, page)), Effect.promise(() => expect(page.getByRole('status')).toBeVisible()), Effect.promise(() => PageActions.evaluate(extension, page, expression))], { discard: true });

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = ChromeExtension.test.extend<{
    readonly open: (path: string, body: string, headers?: Record<string, string>) => Promise<void>;
    readonly copied: () => Promise<string>;
    readonly toast: Locator;
    readonly button: Locator;
    readonly hold: { readonly state: () => Promise<readonly { readonly state: AnimationPlayState; readonly at: number }[]>; readonly freeze: () => Promise<void>; readonly seek: (progress: number) => Promise<void> };
    readonly settled: (target?: Locator) => Promise<void>;
    readonly isolated: (expression: string) => Promise<void>;
    readonly armed: (stub: keyof typeof STUB) => Promise<void>;
    readonly shares: () => Promise<unknown>;
    readonly settle: (outcome: keyof typeof SETTLE) => Promise<unknown>;
    readonly setting: (key: string, value: number) => Promise<unknown>;
}>({
    open: ({ context, page }, use) =>
        use((path, body, headers = {}) => {
            const { origin, href } = new URL(path, 'https://page.test/');
            return Effect.promise(() => context.route(`${origin}/**`, (route) => route.fulfill({ contentType: 'text/html', headers, body: `<!doctype html><html lang="en"><title>Page</title>${body}</html>` }))).pipe(Effect.andThen(Effect.promise(() => page.goto(href))), Effect.asVoid, Effect.runPromise);
        }),
    copied: ({ page }, use) => use(() => page.evaluate(() => navigator.clipboard.readText())),
    toast: ({ page }, use) => use(page.getByRole('status')),
    button: ({ toast }, use) => use(toast.getByRole('button')),
    hold: ({ toast }, use) =>
        use({
            state: () => toast.evaluate((element) => element.getAnimations().flatMap((animation) => (animation instanceof CSSAnimation ? [{ state: animation.playState, at: Number(animation.currentTime) }] : []))),
            freeze: () => toast.evaluate((element) => element.getAnimations().forEach((animation) => animation.pause())),
            seek: (progress) =>
                toast.evaluate((element, fraction) => {
                    element
                        .getAnimations()
                        .flatMap((animation) => (animation instanceof CSSAnimation && animation.effect !== null ? [{ animation, ...animation.effect.getComputedTiming() }] : []))
                        .forEach(({ animation, delay = 0, activeDuration }) => {
                            Object.assign(animation, { currentTime: delay + fraction * Number(activeDuration) });
                        });
                }, progress),
        }),
    settled: ({ toast }, use) => use((target = toast) => expect.poll(() => target.evaluate((element) => element.getAnimations().filter((animation) => animation instanceof CSSTransition).length)).toBe(0)),
    isolated: ({ page, extension }, use) => use((expression) => Effect.runPromise(isolate({ page, extension }, expression))),
    armed: ({ page, extension, toast }, use) =>
        use((stub) => isolate({ page, extension }, STUB[stub]).pipe(Effect.andThen(Effect.promise(() => toast.evaluate((element) => (element instanceof HTMLElement ? element.hidePopover() : undefined)))), Effect.andThen(Effect.promise(() => expect(page.locator('mezrab-toast')).toHaveCount(0))), Effect.runPromise)),
    shares: ({ page, extension }, use) => use(() => PageActions.evaluate(extension, page, 'globalThis.shares')),
    settle: ({ page, extension }, use) => use((outcome) => Effect.promise(() => expect.poll(() => PageActions.evaluate(extension, page, 'globalThis.pending.length')).toBe(1)).pipe(Effect.andThen(Effect.promise(() => PageActions.evaluate(extension, page, SETTLE[outcome]))), Effect.runPromise)),
    setting: ({ context, page }, use) => {
        const scope = Scope.makeUnsafe();
        const settings = context.newPage().then((tab) => tab.goto('chrome://settings').then(() => tab));
        const write = (key: string, value: unknown) =>
            Effect.promise(() => settings.then((tab) => tab.evaluate(`new Promise((resolve) => chrome.settingsPrivate.getPref(${Formatter.formatJson(key)}, (earlier) => chrome.settingsPrivate.setPref(earlier.key, ${Formatter.formatJson(value)}, '', () => resolve(earlier.value))))`)));
        return use((key, value) => Effect.acquireRelease(write(key, value), (earlier) => write(key, earlier)).pipe(Effect.andThen(Effect.promise(() => page.bringToFront())), Scope.provide(scope), Effect.runPromise)).then(() => Effect.runPromise(Scope.close(scope, Exit.void)));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
