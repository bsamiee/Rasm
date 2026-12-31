import { detectPlatform, getKeyboardLayoutStore, loadKeyboardLayout, matchesKeyboardEvent, parseKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Option, Schema, Struct } from 'effect';
import { Subscription, UiSchema } from 'effect/ui';
import { onModifierRelease } from '#/keyboard/modifier-release';

// --- [VALUES] --------------------------------------------------------------------------

const printable = /^(?:[^\p{C}\p{Z}]|\P{ASCII}+)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Event = UiSchema.TaggedEnum({ Invoked: {}, Revealed: {}, Released: {}, Typed: { text: Schema.String }, Queried: { query: Schema.String }, Closed: {} });
const State = Schema.TaggedUnion({ Idle: {}, Arming: {}, Holding: {}, Latched: { query: Schema.String, isModifierHeld: Schema.Boolean }, Committed: {} });
const { Idle, Arming, Holding, Latched, Committed } = State.cases;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHeld = (state: typeof State.Type): boolean => State.matchOrElse(state, { Arming: () => true, Holding: () => true, Latched: ({ isModifierHeld }) => isModifierHeld }, () => false);

const letter = (event: KeyboardEvent): Option.Option<string> => {
    const platform = detectPlatform();
    const modifiers = Struct.omit(parseKeyboardEvent(event, platform), ['code', 'key']);
    const keycap = () =>
        getKeyboardLayoutStore().state?.get(event.code) ??
        Option.getOrElse(
            Array.findFirst('ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789', (name) => matchesKeyboardEvent(event, { ...modifiers, key: name }, platform)),
            () => event.key,
        );
    return Option.some(event).pipe(
        Option.filter(() => modifiers.alt && !(event.isComposing || event.defaultPrevented || modifiers.ctrl || modifiers.meta)),
        Option.map(() => (platform === 'mac' ? keycap() : event.key)),
        Option.map((text) => text.toLowerCase()),
        Option.filter((text) => printable.test(text)),
    );
};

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
    modifierRelease: <Message>(toMessage: () => Message, getDocument = () => document): Subscription.Subscription<Message> =>
        Subscription.direct<() => Message, Message>('SwitcherSession.modifierRelease', [], toMessage, (_context, { emit, enter }) => {
            const controller = onModifierRelease(getDocument(), () => enter((toLatestMessage) => emit(toLatestMessage())));
            return () => controller.abort();
        }),
    letters: <Message>(toMessage: (text: string) => Message, getDocument = () => document): Subscription.Subscription<Message> =>
        Subscription.direct<(text: string) => Message, Message>('SwitcherSession.letters', [], toMessage, (_context, { emit, enter }) => {
            const target = getDocument();
            const controller = onModifierRelease(target, (active) => active.abort());
            const releaseLayout = loadKeyboardLayout();
            target.addEventListener(
                'keydown',
                (event) => {
                    Option.map(letter(event), (text) => {
                        event.preventDefault();
                        enter((toLatestMessage) => emit(toLatestMessage(text)));
                    });
                },
                { capture: true, signal: controller.signal },
            );
            return () => {
                controller.abort();
                releaseLayout();
            };
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherSession };
