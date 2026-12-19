import { assert, it } from '@effect/vitest';
import { KeyboardSession } from '@rasm/web-ui/interaction/keyboard-session';
import { Duration, Effect, Fiber, Option } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const options = KeyboardSession.Options.make({ armDelay: Duration.millis(80) });
const { Invoked, ArmElapsed, ModifierReleased, Typed, QueryChanged, Escaped, Blurred } = KeyboardSession.Event.cases;
const { Idle, Arming, Holding, Latched, Committed, Cancelled } = KeyboardSession.State.cases;
const invoked = Invoked.make({ at: 100 });
const held = ArmElapsed.make({ at: 180 });
const released = ModifierReleased.make({});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { gesture: 'a press released within the delay', events: [invoked, released], state: Committed.make({ reason: 'tap' }), reveal: false },
    { gesture: 'a press held one millisecond short of the delay', events: [invoked, ArmElapsed.make({ at: 179 })], state: Arming.make({ startedAt: 100 }), reveal: false },
    { gesture: 'a press held for the delay', events: [invoked, held], state: Holding.make({ revealedAt: 180 }), reveal: true },
    { gesture: 'repeated invocation at the delay', events: [invoked, Invoked.make({ at: 179 }), Invoked.make({ at: 180 })], state: Holding.make({ revealedAt: 180 }), reveal: true },
    { gesture: 'a hold released', events: [invoked, held, released], state: Committed.make({ reason: 'release' }), reveal: false },
    { gesture: 'typing before the delay ends', events: [invoked, Typed.make({ text: 'g' })], state: Latched.make({ query: 'g' }), reveal: true },
    { gesture: 'typing through a release', events: [invoked, held, Typed.make({ text: 'g' }), released, Typed.make({ text: 'o' })], state: Latched.make({ query: 'go' }), reveal: false },
    { gesture: 'a cleared query', events: [invoked, Typed.make({ text: 'g' }), QueryChanged.make({ query: '' })], state: Latched.make({ query: '' }), reveal: false },
    { gesture: 'a press while latched', events: [invoked, Typed.make({ text: 'g' }), Invoked.make({ at: 260 })], state: Holding.make({ revealedAt: 260 }), reveal: false },
    { gesture: 'Escape while latched', events: [invoked, Typed.make({ text: 'g' }), Escaped.make({})], state: Cancelled.make({ reason: 'escape' }), reveal: false },
    { gesture: 'a lost focus while held', events: [invoked, held, Blurred.make({})], state: Cancelled.make({ reason: 'blur' }), reveal: false },
    { gesture: 'Escape with no session', events: [Escaped.make({})], state: Idle.make({}), reveal: false },
])('reaches $state._tag after $gesture', ({ events, state, reveal }) => {
    const last = events.reduce<Pick<ReturnType<typeof KeyboardSession.transition>, 'state' | 'reveal'>>(({ state: current }, event) => KeyboardSession.transition(current, event, options), { state: KeyboardSession.initial, reveal: false });

    assert.deepStrictEqual({ state: last.state, reveal: last.reveal }, { state, reveal });
});

it.each([
    { pressed: {}, chord: undefined, isHeld: false },
    { pressed: { altKey: true }, chord: undefined, isHeld: true },
    { pressed: { altKey: true, shiftKey: true }, chord: { alt: true, shift: true }, isHeld: true },
    { pressed: { altKey: true }, chord: { alt: true, shift: true }, isHeld: false },
    { pressed: { shiftKey: true }, chord: { alt: true, shift: true }, isHeld: false },
    { pressed: { shiftKey: true }, chord: undefined, isHeld: false },
    { pressed: { altKey: true }, chord: {}, isHeld: false },
])('finds chord $chord held by $pressed to be $isHeld', ({ pressed, chord, isHeld }) => {
    assert.strictEqual(KeyboardSession.modifiersHeld({ altKey: false, ctrlKey: false, metaKey: false, ...pressed }, chord), isHeld);
});

it.effect(
    'arms once the delay has passed',
    Effect.fnUntraced(function* () {
        const armed = yield* Effect.forkChild(KeyboardSession.arm(Duration.millis(80)));
        yield* TestClock.adjust('79 millis');
        assert.isUndefined(armed.pollUnsafe());
        yield* TestClock.adjust('1 millis');

        assert.deepStrictEqual(yield* Fiber.join(armed), ArmElapsed.make({ at: 80 }));
    }),
);

it.effect.each([
    { code: 'KeyQ', character: Option.some('a') },
    { code: 'KeyZ', character: Option.some('z') },
    { code: 'F13', character: Option.none() },
])(
    'reads $code through a partial AZERTY map, then the US layout',
    Effect.fnUntraced(function* ({ code, character }) {
        const layout = yield* KeyboardSession.layout(new Map([['KeyQ', 'a']]));

        assert.deepStrictEqual(yield* layout.character(code), character);
    }),
);

it.effect(
    'reads the current browser layout and uses the US layout when the browser reports no keys',
    Effect.fnUntraced(function* () {
        const keyboard = {
            getLayoutMap: vi
                .fn<() => Promise<Map<string, string>>>()
                .mockResolvedValue(new Map())
                .mockResolvedValueOnce(new Map([['KeyQ', 'a']]))
                .mockRejectedValueOnce(new Error('Keyboard layout unavailable')),
        };
        const { character } = yield* KeyboardSession.layout(keyboard);

        assert.deepStrictEqual(yield* Effect.all([character('KeyQ'), character('KeyQ'), character('KeyQ')]), [Option.some('a'), Option.some('q'), Option.some('q')]);
    }),
);
