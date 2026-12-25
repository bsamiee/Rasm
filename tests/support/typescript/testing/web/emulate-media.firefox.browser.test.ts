import { assert, it } from '@effect/vitest';
import { Effect } from 'effect';
import { emulateMedia } from '#/web/emulate-media';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'fails where Firefox prints in light colors only, and leaves nothing emulated',
    Effect.fnUntraced(function* () {
        const { message } = yield* Effect.flip(Effect.scoped(emulateMedia({ colorScheme: 'dark', media: 'print' })));

        assert.include(message, 'firefox keeps its answer to (prefers-color-scheme: dark)');
        assert.deepStrictEqual(
            ['print', '(prefers-color-scheme: dark)'].map((query) => matchMedia(query).matches),
            [false, false],
        );
    }),
);
