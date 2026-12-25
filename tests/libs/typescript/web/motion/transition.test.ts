import { assert, it } from '@effect/vitest';
import { Transition } from '@rasm/web-motion/transition';
import { Duration, Effect, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([Transition.spring('150 millis', 0.2), Transition.spring('90 millis'), Transition.bezier('112.5 millis', [0.2, 0, 0, 1])])('ends at the millisecond its movement comes to rest', (transition) => {
    const { duration } = transition.timing();
    const path = transition.between(0, 1);

    assert.isFalse(path(duration - 1).settled);
    assert.isTrue(path(duration).settled);
});

it.effect.each([
    { rule: 'a spring without a length', field: 'visualDuration', refused: { _tag: 'Spring', visualDuration: Duration.zero, bounce: 0 }, accepted: { _tag: 'Spring', visualDuration: Duration.millis(1), bounce: 0 } },
    { rule: 'a bounce that never settles', field: 'bounce', refused: { _tag: 'Spring', visualDuration: Duration.seconds(1), bounce: 1 }, accepted: { _tag: 'Spring', visualDuration: Duration.seconds(1), bounce: 0.99 } },
    { rule: 'a control point outside the time of its curve', field: 'points', refused: { _tag: 'Bezier', duration: Duration.seconds(1), points: [1.2, 0, 0, 1] }, accepted: { _tag: 'Bezier', duration: Duration.seconds(1), points: [1, 1.2, 0, 1] } },
] satisfies readonly { readonly rule: string; readonly field: string; readonly refused: Transition['curve']; readonly accepted: Transition['curve'] }[])(
    'refuses $rule at $field',
    Effect.fnUntraced(function* ({ field, refused, accepted }) {
        assert.include((yield* Effect.flip(Schema.decodeEffect(Transition)({ curve: refused }))).message, `["${field}"]`);
        yield* Schema.decodeEffect(Transition)({ curve: accepted });
    }),
);
