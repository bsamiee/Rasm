import { assert } from '@effect/vitest';
import type { CDPSession } from '@vitest/browser-playwright';
import { Effect } from 'effect';
import { cdp } from 'vitest/browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const countLayouts = <E, R>(work: Effect.Effect<unknown, E, R>): Effect.Effect<number, E, R> =>
    Effect.gen(function* () {
        const session: CDPSession = cdp();
        const count = Effect.map(
            Effect.promise(() => session.send('Performance.getMetrics')),
            ({ metrics }) => metrics.find(({ name }) => name === 'LayoutCount')?.value ?? assert.fail('Missing LayoutCount metric'),
        );
        yield* Effect.promise(() => session.send('Performance.enable'));
        const before = yield* count;
        yield* work;
        return (yield* count) - before;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { countLayouts };
