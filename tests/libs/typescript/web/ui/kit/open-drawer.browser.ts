import { expect } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const openDrawer = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    const opened = yield* openCase(state);
    const layers = page.getByTestId('layers');
    yield* opened.pressButton('Open layers');
    yield* Effect.promise(() => expect.poll(() => layers.element().contains(document.activeElement)).toBe(true));
    return { ...opened, layers };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openDrawer };
