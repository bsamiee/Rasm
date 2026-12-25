import { Effect, type Scope } from 'effect';
import { test } from '#/playwright/test';

// --- [FIXTURES] ------------------------------------------------------------------------

const appTest = <App extends { readonly origin: string; readonly takeLines: Effect.Effect<readonly string[]> }, E>(serve: Effect.Effect<App, E, Scope.Scope>) =>
    test.extend<object, { readonly app: App }>({
        app: [
            ({}, use) =>
                serve.pipe(
                    Effect.flatMap((app) => Effect.promise(() => use(app))),
                    Effect.scoped,
                    Effect.runPromise,
                ),
            { scope: 'worker' },
        ],
        baseURL: ({ app: { origin } }, use) => use(origin),
        problems: async ({ app: { takeLines }, problems }, use) => {
            await use(problems);
            const lines = await Effect.runPromise(takeLines);
            lines.forEach((line) => {
                problems.report(`server: ${line}`);
            });
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { appTest };
