import { it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { MotionPolicyCases } from '#/policy.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { regions: 'nothing itself', state: MotionPolicyCases.followed, moving: ['system', 'system'], still: ['reduced', 'reduced'] },
    { regions: 'no motion, around one that reduces it', state: MotionPolicyCases.stopped, moving: ['disabled', 'disabled'], still: ['disabled', 'disabled'] },
    { regions: 'less motion, around one without any', state: MotionPolicyCases.stoppedInside, moving: ['reduced', 'disabled'], still: ['reduced', 'disabled'] },
    { regions: 'less motion, around one that asks for nothing', state: MotionPolicyCases.reducedAround, moving: ['reduced', 'reduced'], still: ['reduced', 'reduced'] },
] as const)(
    'gives the strictest of the regions and the reader’s own setting where a page asks for $regions',
    Effect.fnUntraced(function* ({ state, moving, still }) {
        const { expectStatus } = yield* openCase(state);
        const shares = ([outer, inner]: readonly [string, string]) => Effect.andThen(expectStatus('Outer', outer), expectStatus('Inner', inner));
        yield* shares(moving);
        yield* Effect.scoped(Effect.andThen(emulateMedia({ reducedMotion: 'reduce' }), shares(still)));

        yield* shares(moving);
    }),
);
