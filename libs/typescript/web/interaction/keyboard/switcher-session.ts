import { detectPlatform, getKeyboardLayoutStore, loadKeyboardLayout, matchesKeyboardEvent, parseKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Option, Schema, Struct } from 'effect';
import { Subscription, UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const State = Schema.TaggedUnion({ Idle: {}, Arming: {}, Holding: {}, Latched: { query: Schema.String, isModifierHeld: Schema.Boolean }, Committed: {} });

const Event = UiSchema.TaggedEnum({ Invoked: {}, Revealed: {}, Released: {}, Typed: { text: Schema.String }, Queried: { query: Schema.String }, Closed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const { Idle, Arming, Holding, Latched, Committed } = State.cases;

const printable = /^(?:[^\p{C}\p{Z}]|\P{ASCII}+)$/v;

const letter = (event: KeyboardEvent): Option.Option<string> => {
    const modifiers = Struct.omit(parseKeyboardEvent(event), ['code', 'key']);
    const keycap = () =>
        Option.fromNullishOr(getKeyboardLayoutStore().state?.get(event.code)).pipe(
            Option.orElse(() => Array.findFirst('ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789', (name) => matchesKeyboardEvent(event, { ...modifiers, key: name }))),
            Option.getOrElse(() => event.key),
        );
    return Option.some(modifiers.alt && detectPlatform() === 'mac' ? keycap() : event.key).pipe(
        Option.map((text) => text.toLowerCase()),
        Option.filter((text) => event.altKey && !(event.isComposing || event.defaultPrevented || event.ctrlKey || event.metaKey) && printable.test(text)),
    );
};

const onRelease = (target: Document, release: (controller: AbortController) => void) => {
    const controller = new AbortController();
    const hear = (event: KeyboardEvent | PointerEvent): void => (!(event.altKey || event.ctrlKey || event.metaKey) && (event.type === 'keyup' || ('movementX' in event && (event.movementX !== 0 || event.movementY !== 0))) ? release(controller) : undefined);
    (['keyup', 'pointermove'] as const).forEach((type) => target.addEventListener(type, hear, { capture: true, signal: controller.signal }));
    return controller;
};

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
    modifierRelease: <Message>(toMessage: () => Message, getDocument = () => document): Subscription.Subscription<Message> =>
        Subscription.direct<() => Message, Message>('SwitcherSession.modifierRelease', [], toMessage, (_context, { emit, enter }) => {
            const controller = onRelease(getDocument(), () => enter((toLatestMessage) => emit(toLatestMessage())));
            return () => controller.abort();
        }),
    letters: <Message>(toMessage: (text: string) => Message, getDocument = () => document): Subscription.Subscription<Message> =>
        Subscription.direct<(text: string) => Message, Message>('SwitcherSession.letters', [], toMessage, (_context, { emit, enter }) => {
            const target = getDocument();
            const controller = onRelease(target, (active) => active.abort());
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
