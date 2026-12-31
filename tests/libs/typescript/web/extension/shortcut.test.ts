import type { Page } from '@playwright/test';
import { Effect } from 'effect';
import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [FIXTURES] ------------------------------------------------------------------------

const listShortcutPages = (page: Page) =>
    Effect.promise(() =>
        page.evaluate(async () => {
            const { modules } = globalThis.window;
            await modules.Effect.runPromise(modules.ExtensionShortcut.openMissing());
            const tabs = await browser.tabs.query({});
            return tabs.map(({ pendingUrl, url }) => pendingUrl ?? url).filter((url) => url?.startsWith('chrome://extensions'));
        }),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it('opens the shortcuts page where another extension holds a key the manifest suggests, and none for a command that suggests no key', async ({ chrome: { context, load }, page }) => {
    const listed = await Effect.runPromise(
        Effect.scoped(
            Effect.gen(function* () {
                const first = yield* listShortcutPages(page);
                const { url } = yield* load;
                const other = yield* Effect.acquireDisposable(Effect.promise(() => context.newPage()));
                yield* Effect.promise(() => other.goto(url));
                return { first, second: yield* listShortcutPages(other) };
            }),
        ),
    );

    expect(listed).toStrictEqual({ first: [], second: ['chrome://extensions/shortcuts'] });
});
