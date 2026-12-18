import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { type Page, test } from '@playwright/test';
import { Effect, Layer } from 'effect';
import { Published } from '#/served';

// --- [COMPOSITION] ---------------------------------------------------------------------

const portfolio = test.extend<{ readonly owner: Page }, { readonly site: { readonly origin: string; readonly publish: (shown: Published) => Promise<void>; readonly reset: () => Promise<void> } }>({
    site: [
        ({}, use) =>
            Effect.provide(Published.serve, Layer.merge(layerNodeHttp, layer)).pipe(
                Effect.flatMap(({ origin, reset }) => Effect.promise(() => use({ origin, publish: (shown: Published) => Published.publish(origin, shown).pipe(Effect.provide(layerNodeHttp), Effect.runPromise), reset: () => Effect.runPromise(reset) }))),
                Effect.scoped,
                Effect.runPromise,
            ),
        { scope: 'worker' },
    ],
    baseURL: ({ site: { origin } }, use) => use(origin),
    owner: ({ browser, baseURL }, use) =>
        Effect.acquireDisposable(Effect.promise(() => browser.newContext({ extraHTTPHeaders: Published.OWNER, ...(baseURL !== undefined && { baseURL }) }))).pipe(
            Effect.flatMap((context) => Effect.promise(() => context.newPage().then(use))),
            Effect.scoped,
            Effect.runPromise,
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { portfolio };
