import { assert, it } from '@effect/vitest';
import { KeyboardSession } from '@rasm/web-ui/interaction/keyboard-session';
import { Deferred, Duration, Effect, Exit, Fiber, Option, Schema } from 'effect';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const options = KeyboardSession.Options.make({ armDelay: Duration.millis(80) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('commits a rapid tap before armDelay without revealing, and supports full hold-and-latch transitions', () => {
    const armed = KeyboardSession.transition(KeyboardSession.initial, KeyboardSession.Event.cases.Invoked.make({ at: 100 }), options);
    assert.strictEqual(armed.state._tag, 'Arming');
    assert.isFalse(armed.reveal);
    assert.isTrue(armed.step);
    const tapped = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ModifierReleased.make({}), options);
    assert.deepStrictEqual(tapped.state, { _tag: 'Committed', reason: 'tap' });

    const tooEarly = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ArmElapsed.make({ at: 150 }), options);
    assert.deepStrictEqual(tooEarly.state, armed.state);
    assert.isFalse(tooEarly.reveal);

    const held = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ArmElapsed.make({ at: 180 }), options);
    assert.strictEqual(held.state._tag, 'Holding');
    assert.isTrue(held.reveal);

    const latched = KeyboardSession.transition(held.state, KeyboardSession.Event.cases.Typed.make({ text: 'g' }), options);
    assert.deepStrictEqual(latched.state, { _tag: 'Latched', query: 'g' });

    const releasedWhileLatched = KeyboardSession.transition(latched.state, KeyboardSession.Event.cases.ModifierReleased.make({}), options);
    assert.deepStrictEqual(releasedWhileLatched.state, { _tag: 'Latched', query: 'g' });

    const clearedQuery = KeyboardSession.transition(releasedWhileLatched.state, KeyboardSession.Event.cases.QueryChanged.make({ query: '' }), options);
    assert.deepStrictEqual(clearedQuery.state, { _tag: 'Latched', query: '' });

    const unlatched = KeyboardSession.transition(clearedQuery.state, KeyboardSession.Event.cases.Invoked.make({ at: 260 }), options);
    assert.strictEqual(unlatched.state._tag, 'Holding');
    assert.isTrue(unlatched.step);

    const escaped = KeyboardSession.transition(clearedQuery.state, KeyboardSession.Event.cases.Escaped.make({}), options);
    assert.deepStrictEqual(escaped.state, { _tag: 'Cancelled', reason: 'escape' });

    assert.isTrue(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false }));
    assert.isFalse(KeyboardSession.modifiersHeld({ altKey: false, ctrlKey: false, metaKey: false }));
    assert.isTrue(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: true }, { alt: true, shift: true }));
    assert.isFalse(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: false }, { alt: true, shift: true }));
    assert.isFalse(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: false }, {}));
});

it.effect(
    'arms with Effect Clock and resolves keyboard layout maps with ASCII fallback',
    Effect.fnUntraced(function* () {
        const fiber = yield* Effect.forkChild(KeyboardSession.arm(Duration.millis(80)));
        yield* TestClock.adjust('80 millis');
        const elapsed = yield* Fiber.join(fiber);
        assert.strictEqual(elapsed._tag, 'ArmElapsed');

        const azerty = yield* Effect.flatMap(KeyboardSession.layout(new Map([['KeyQ', 'a']])), ({ character }) => Effect.all([character('KeyQ'), character('KeyZ'), character('Digit1')]));
        assert.deepStrictEqual(azerty, [Option.some('a'), Option.some('z'), Option.some('1')]);

        const fallback = yield* Effect.flatMap(KeyboardSession.layout(), ({ character }) => Effect.all([character('KeyA'), character('Digit9'), character('UnknownKey')]));
        assert.deepStrictEqual(fallback, [Option.some('a'), Option.some('9'), Option.none()]);
    }),
);

it.effect(
    'caches the keyboard layout and falls back when layoutchange reports no keys',
    Effect.fnUntraced(function* () {
        const target = new EventTarget();
        const refreshed = yield* Deferred.make<void>();
        const layouts = [
            () => Promise.resolve(new Map([['KeyQ', 'a']])),
            () =>
                Promise.resolve(new Map<string, string>()).finally(() => {
                    Deferred.doneUnsafe(refreshed, Exit.void);
                }),
        ];
        const calls = new Set<number>();
        const fakeKeyboard = Object.assign(target, {
            getLayoutMap: () => {
                const index = calls.size;
                calls.add(index);
                return layouts[Math.min(index, layouts.length - 1)]?.() ?? Promise.resolve(new Map<string, string>());
            },
        });
        const { character, map } = yield* KeyboardSession.layout(fakeKeyboard);
        const first = yield* character('KeyQ');
        const second = yield* character('KeyQ');
        const countBeforeChange = calls.size;
        target.dispatchEvent(new Event('layoutchange'));
        yield* Deferred.await(refreshed);
        yield* Effect.yieldNow;
        const after = yield* character('KeyQ');
        assert.deepStrictEqual({ first, second, countBeforeChange, after }, { first: Option.some('a'), second: Option.some('a'), countBeforeChange: 1, after: Option.some('q') });
        assert.strictEqual((yield* map).get('KeyQ'), 'q');
        assert.strictEqual(calls.size, 2);
    }, Effect.scoped),
);

it.prop(
    'preserves tap-commit, latch-retention, and active-cancellation invariants across arbitrary timings',
    { delayMs: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 400 })), startAt: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 10_000 })), text: Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(8)) },
    ({ delayMs, startAt, text }) => {
        const opts = KeyboardSession.Options.make({ armDelay: Duration.millis(delayMs) });
        const armed = KeyboardSession.transition(KeyboardSession.initial, KeyboardSession.Event.cases.Invoked.make({ at: startAt }), opts);
        assert.strictEqual(armed.state._tag, 'Arming');
        assert.isFalse(armed.reveal);
        assert.deepStrictEqual(KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ModifierReleased.make({}), opts).state, { _tag: 'Committed', reason: 'tap' });

        const held = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ArmElapsed.make({ at: startAt + delayMs }), opts);
        assert.strictEqual(held.state._tag, 'Holding');
        assert.isTrue(held.reveal);

        const latched = KeyboardSession.transition(held.state, KeyboardSession.Event.cases.Typed.make({ text }), opts);
        assert.deepStrictEqual(latched.state, { _tag: 'Latched', query: text });
        assert.deepStrictEqual(KeyboardSession.transition(latched.state, KeyboardSession.Event.cases.ModifierReleased.make({}), opts).state, latched.state);
        assert.deepStrictEqual(KeyboardSession.transition(latched.state, KeyboardSession.Event.cases.Escaped.make({}), opts).state, { _tag: 'Cancelled', reason: 'escape' });
    },
    { arbitrary: { seed: 2029 } },
);
