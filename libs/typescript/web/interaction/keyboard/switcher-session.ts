import { detectPlatform, getKeyboardLayoutStore, loadKeyboardLayout, matchesKeyboardEvent, parseKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Effect, MutableRef, Option, Schema, Stream, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { listenSynchronously } from '#/synchronous-stream';

// --- [TYPES] ---------------------------------------------------------------------------

const State = Schema.TaggedUnion({ Idle: {}, Arming: {}, Holding: {}, Latched: { query: Schema.String, isModifierHeld: Schema.Boolean }, Committed: {} });

const Event = UiSchema.TaggedEnum({ Invoked: {}, Revealed: {}, Released: {}, Typed: { text: Schema.String }, Queried: { query: Schema.String }, Closed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const { Idle, Arming, Holding, Latched, Committed } = State.cases;

const keycaps = [...Array.makeBy(26, (index) => String.fromCodePoint(65 + index)), ...Array.makeBy(10, (digit) => `${digit}`)];

const letter = (event: KeyboardEvent): Option.Option<string> => {
    const modifiers = Struct.omit(parseKeyboardEvent(event), ['code', 'key']);
    const keycap = () =>
        Option.fromNullishOr(getKeyboardLayoutStore().state?.get(event.code)).pipe(
            Option.orElse(() => Array.findFirst(keycaps, (name) => matchesKeyboardEvent(event, { ...modifiers, key: name }))),
            Option.getOrElse(() => event.key),
        );
    return Option.some(modifiers.alt && detectPlatform() === 'mac' ? keycap() : event.key).pipe(
        Option.map((text) => text.toLowerCase()),
        Option.filter((text) => event.altKey && !(event.isComposing || event.defaultPrevented || event.ctrlKey || event.metaKey) && /^(?:[^\p{C}\p{Z}]|\P{ASCII}+)$/v.test(text)),
    );
};

const isRelease = (event: KeyboardEvent | PointerEvent): boolean => !(event.altKey || event.ctrlKey || event.metaKey) && (event.type === 'keyup' || ('movementX' in event && (event.movementX !== 0 || event.movementY !== 0)));

const isHeld = (state: typeof State.Type): boolean => State.matchOrElse(state, { Arming: () => true, Holding: () => true, Latched: ({ isModifierHeld }) => isModifierHeld }, () => false);

const SwitcherSession = {
    State,
    Event,
    initial: Idle.make({}),
    isHeld,
    transition: (state: typeof State.Type, event: typeof Event.Type): typeof State.Type =>
        Event.match(event, {
            Closed: () => Idle.make({}),
            Queried: ({ query }) => Latched.make({ query, isModifierHeld: isHeld(state) }),
            Invoked: () => State.matchOrElse(state, { Idle: () => Arming.make({}), Committed: () => Arming.make({}), Latched: () => Holding.make({}) }, () => state),
            Revealed: () => (State.guards.Arming(state) ? Holding.make({}) : state),
            Released: () => State.matchOrElse(state, { Arming: () => Committed.make({}), Holding: () => Committed.make({}), Latched: ({ query }) => Latched.make({ query, isModifierHeld: false }) }, () => state),
            Typed: ({ text }) => State.matchOrElse(state, { Arming: () => Latched.make({ query: text, isModifierHeld: true }), Holding: () => Latched.make({ query: text, isModifierHeld: true }), Latched: ({ query, isModifierHeld }) => Latched.make({ query: query + text, isModifierHeld }) }, () => state),
        }),
    modifierRelease: (document: Document): Stream.Stream<KeyboardEvent | PointerEvent> => Stream.merge(Stream.fromEventListener<KeyboardEvent>(document, 'keyup', { capture: true }), Stream.fromEventListener<PointerEvent>(document, 'pointermove', { capture: true })).pipe(Stream.filter(isRelease), Stream.take(1)),
    letters: (document: Document): Stream.Stream<string> =>
        Stream.unwrap(
            listenSynchronously<string>((emit) =>
                Effect.gen(function* () {
                    yield* Effect.acquireRelease(Effect.sync(loadKeyboardLayout), (release) => Effect.sync(release));
                    const signal = yield* Effect.abortSignal;
                    const isReleased = MutableRef.make(false);
                    const stopAtRelease = (event: KeyboardEvent | PointerEvent) => {
                        MutableRef.update(isReleased, (wasReleased) => wasReleased || isRelease(event));
                    };
                    document.addEventListener('keyup', stopAtRelease, { capture: true, signal });
                    document.addEventListener('pointermove', stopAtRelease, { capture: true, signal });
                    document.addEventListener(
                        'keydown',
                        (event) => {
                            Option.map(MutableRef.get(isReleased) ? Option.none() : letter(event), (text) => {
                                event.preventDefault();
                                emit(text);
                            });
                        },
                        { capture: true, signal },
                    );
                }),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherSession };
