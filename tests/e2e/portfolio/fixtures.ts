import { type Page, test } from '@playwright/test';
import { Effect } from 'effect';
import { content } from '#/rendering';
import { OWNER, type Published, platform, published, served } from '#/served';

// --- [COMPOSITION] ---------------------------------------------------------------------

const site = test.extend<{ readonly owner: Page }, { readonly site: { readonly origin: string; readonly publish: (shown: Published) => Promise<void>; readonly reset: () => Promise<void> } }>({
    site: [
        ({}, use) =>
            Effect.provide(served, platform).pipe(
                Effect.flatMap(({ origin, reset }) => Effect.promise(() => use({ origin, publish: (shown: Published) => published(origin, shown).pipe(Effect.provide(platform), Effect.runPromise), reset: () => Effect.runPromise(reset) }))),
                Effect.scoped,
                Effect.runPromise,
            ),
        { scope: 'worker' },
    ],
    baseURL: ({ site: { origin } }, use) => use(origin),
    owner: ({ browser, baseURL }, use) =>
        Effect.acquireDisposable(Effect.promise(() => browser.newContext({ extraHTTPHeaders: OWNER, ...(baseURL !== undefined && { baseURL }) }))).pipe(
            Effect.flatMap((context) => Effect.promise(() => context.newPage().then(use))),
            Effect.scoped,
            Effect.runPromise,
        ),
});

const blank = site.extend<{ readonly blank: void }>({ blank: [({ site: { reset } }, use) => reset().then(use), { auto: true }] });

const shown = site.extend<object, { readonly published: void }>({
    published: [
        ({ site: { reset, publish } }, use) =>
            reset()
                .then(() => publish(content))
                .then(use),
        { scope: 'worker', auto: true },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { blank, shown };
