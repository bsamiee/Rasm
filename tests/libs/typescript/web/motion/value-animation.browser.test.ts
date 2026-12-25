import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ValueAnimationCases } from '#/value-animation.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'shows its number at once where motion is reduced, and still says that it arrived',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ValueAnimationCases.reduced);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Count' })));

        yield* expectStatus('Drawings', '480');
        yield* expectStatus('Settled', '1');
    }),
);

it.effect.each([
    { value: 'a number that moves', state: ValueAnimationCases.counting },
    { value: 'a value that is no movement, where motion is reduced', state: ValueAnimationCases.fading },
])(
    'takes its time over $value',
    Effect.fnUntraced(function* ({ state }) {
        yield* openCase(state);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Count' })));

        yield* Effect.promise(() => expect.poll(() => Number(page.getByRole('status', { name: 'Drawings' }).element().textContent)).toSatisfy((value) => Number(value) > 0 && Number(value) < 480));
    }),
);
