import { detectPlatform, matchesKeyboardEvent, parseKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Option, Schema, Stream, Struct } from 'effect';
import { UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const State = Schema.TaggedUnion({ Idle: {}, Arming: {}, Holding: {}, Latched: { query: Schema.String }, Committed: {} });

const Event = UiSchema.TaggedEnum({ Invoked: {}, Revealed: {}, Released: {}, Typed: { text: Schema.String }, Queried: { query: Schema.String }, Closed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const { Idle, Arming, Holding, Latched, Committed } = State.cases;

const keycaps = [...Array.makeBy(26, (at) => String.fromCodePoint(65 + at)), ...Array.makeBy(10, (digit) => `${digit}`)];

const SwitcherSession = {
    State,
    Event,
    initial: Idle.make({}),
    transition: (state: typeof State.Type, event: typeof Event.Type): typeof State.Type =>
        Event.match(event, {
            Closed: () => Idle.make({}),
            Queried: ({ query }) => Latched.make({ query }),
            Invoked: () => State.matchOrElse(state, { Idle: () => Arming.make({}), Committed: () => Arming.make({}), Latched: () => Holding.make({}) }, () => state),
            Revealed: () => (State.guards.Arming(state) ? Holding.make({}) : state),
            Released: () => (State.isAnyOf(['Arming', 'Holding'])(state) ? Committed.make({}) : state),
            Typed: ({ text }) => State.matchOrElse(state, { Arming: () => Latched.make({ query: text }), Holding: () => Latched.make({ query: text }), Latched: ({ query }) => Latched.make({ query: query + text }) }, () => state),
        }),
    released: (document: Document): Stream.Stream<KeyboardEvent | PointerEvent> =>
        Stream.merge(Stream.fromEventListener<KeyboardEvent>(document, 'keyup', { capture: true }), Stream.fromEventListener<PointerEvent>(document, 'pointermove', { capture: true })).pipe(
            Stream.filter(({ altKey, ctrlKey, metaKey }) => !(altKey || ctrlKey || metaKey)),
            Stream.take(1),
        ),
    typed: (event: KeyboardEvent): Option.Option<string> => {
        const held = Struct.omit(parseKeyboardEvent(event), ['code', 'key']);
        const keycap = held.alt && detectPlatform() === 'mac' ? Array.findFirst(keycaps, (letter) => matchesKeyboardEvent(event, { ...held, key: letter })) : Option.none();
        return keycap.pipe(
            Option.map((letter) => letter.toLowerCase()),
            Option.orElseSome(() => event.key),
            Option.filter((text) => !event.isComposing && /^\P{C}$/v.test(text)),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherSession };
