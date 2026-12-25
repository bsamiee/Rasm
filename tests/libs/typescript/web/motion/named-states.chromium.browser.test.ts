import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/index.css';
import { assert, it } from '@effect/vitest';
import { NamedStates } from '@rasm/testing/web/named-states';
import { Effect } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(NamedStates.from(import.meta.glob('./**/*.cases.ts', { eager: true })))(
    '$name serves everyone, animates without layout and leaves nothing behind',
    Effect.fnUntraced(function* (state) {
        assert.deepStrictEqual(yield* NamedStates.faults(state), []);
    }),
);
