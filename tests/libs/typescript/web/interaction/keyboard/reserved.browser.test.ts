import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, server, userEvent } from 'vitest/browser';
import { ReservedKeysCases } from '#/keyboard/reserved.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'says what the browser gave, the full screen and its keys, and leaves shortcuts working in it',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ReservedKeysCases.deck);
        yield* Effect.addFinalizer(() => Effect.promise(() => (document.fullscreenElement === null ? Promise.resolve() : document.exitFullscreen())));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Present' })));
        yield* reads('Reports', /./v);
        const surface = { chromium: 'fullscreen', firefox: 'locked', webkit: 'fullscreen' }[server.browser] ?? '';
        const given = document.fullscreenElement === null ? 'refused' : surface;
        yield* reads('Reports', given);
        assert.include([null, 'main'], document.fullscreenElement?.localName ?? null);
        yield* keys('n');
        yield* reads('Reports', `${given} next`);
    }),
);
