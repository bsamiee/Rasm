import process from 'node:process';
import { chromium, type Page } from '@playwright/test';
import { UnpackedExtension } from '@rasm/web-extension/unpacked.node';
import { Array, Effect, Option, Predicate, Record, Scope } from 'effect';
import { test } from '#/playwright/test';

// --- [TYPES] ---------------------------------------------------------------------------

type ChromeExtension = ReturnType<typeof promised> & { readonly openIncognito: () => Promise<{ readonly page: Page; readonly extension: ChromeExtension }> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const promised = (extension: UnpackedExtension) => {
    const run =
        <Arguments extends unknown[], Value, Failure>(member: (this: UnpackedExtension, ...args: Arguments) => Effect.Effect<Value, Failure>) =>
        (...args: Arguments) =>
            Effect.runPromise(member.apply(extension, args));
    return {
        errors: extension.errors,
        id: extension.id,
        origin: extension.origin,
        allowFileAccess: run(extension.allowFileAccess),
        dispatchCommand: run(extension.dispatchCommand),
        evaluate: run(extension.evaluate),
        openPopup: run(extension.openPopup),
        readAction: run(extension.readAction),
        reload: run(extension.reload),
        setZoom: run(extension.setZoom),
        startWorker: run(extension.startWorker),
        stopWorker: run(extension.stopWorker),
        triggerAction: run(extension.triggerAction),
    };
};

const withIncognito = (extension: UnpackedExtension, scope: Scope.Scope): ChromeExtension => ({
    ...promised(extension),
    openIncognito: () =>
        extension.openIncognito().pipe(
            Effect.map((opened) => ({ page: opened.page, extension: withIncognito(opened.extension, scope) })),
            Scope.provide(scope),
            Effect.runPromise,
        ),
});

// --- [FIXTURES] ------------------------------------------------------------------------

const ChromeExtension = {
    test: (folder: string) =>
        test.extend<{ readonly closeTabs: () => Promise<void>; readonly extension: ChromeExtension }>({
            browser: [
                async ({ headless, launchOptions }, use, { project }) => {
                    process.env['PW_CHROMIUM_ATTACH_TO_OTHER'] = '1';
                    const { viewport, deviceScaleFactor, colorScheme, locale, timezoneId, contextOptions } = project.use;
                    const { args, ...launch } = UnpackedExtension.launch;
                    await using context = await chromium.launchPersistentContext('', {
                        ...launchOptions,
                        ...launch,
                        ...Record.filter({ viewport, deviceScaleFactor, colorScheme, locale, timezoneId }, Predicate.isNotUndefined),
                        ...contextOptions,
                        headless,
                        args: [...args, ...(launchOptions.args ?? []), ...(deviceScaleFactor === undefined ? [] : [`--force-device-scale-factor=${deviceScaleFactor}`])],
                    });
                    await use(Option.getOrThrow(Option.fromNullOr(context.browser())));
                },
                { scope: 'worker' },
            ],
            closeTabs: async ({ browser }, use) => {
                const session = await browser.newBrowserCDPSession();
                const pages = () => new Set(browser.contexts().flatMap((context) => context.pages()));
                const tabs = () => session.send('Target.getTargets', { filter: [{ type: 'tab' }] }).then(({ targetInfos }) => new Set(targetInfos.map(({ targetId }) => targetId)));
                const open = { pages: pages(), tabs: await tabs() };
                await use(async () => {
                    await Promise.all([...pages().difference(open.pages)].map((page) => page.close()));
                    const left = await tabs();
                    await Promise.all([...left.difference(open.tabs)].map((targetId) => session.send('Target.closeTarget', { targetId })));
                });
                await session.detach();
            },
            context: async ({ browser, closeTabs }, use) => {
                const context = Array.getUnsafe(browser.contexts(), 0);
                await use(context);
                await closeTabs();
                await context.unrouteAll({ behavior: 'ignoreErrors' });
            },
            extension: ({ context, closeTabs, problems }, use) =>
                Effect.all([UnpackedExtension.load(context, folder), Effect.scope]).pipe(
                    Effect.flatMap(([extension, scope]) =>
                        Effect.promise(async () => {
                            await use(withIncognito(extension, scope));
                            await closeTabs();
                            extension.errors.forEach((error) => {
                                problems.report(`service worker: ${error}`);
                            });
                        }),
                    ),
                    Effect.scoped,
                    Effect.runPromise,
                ),
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChromeExtension };
