import { Array, Clock, Context, Duration, Effect, Layer, Option, Queue, Ref, Schema, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Transition = {
    readonly state: typeof State.Type;
    readonly reveal: boolean;
    readonly step: boolean;
    readonly arm: Option.Option<Duration.Duration>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASCII_LAYOUT: ReadonlyMap<string, string> = new Map([
    ...Array.makeBy(26, (offset) => {
        const upper = String.fromCharCode(65 + offset);
        return [`Key${upper}`, upper.toLowerCase()] as const;
    }),
    ...Array.makeBy(10, (digit) => [`Digit${digit}`, `${digit}`] as const),
    ['Minus', '-'],
    ['Equal', '='],
    ['BracketLeft', '['],
    ['BracketRight', ']'],
    ['Backslash', '\\'],
    ['Semicolon', ';'],
    ['Quote', "'"],
    ['Backquote', '`'],
    ['Comma', ','],
    ['Period', '.'],
    ['Slash', '/'],
    ['Space', ' '],
]);

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ armDelay: Schema.Duration })) {}

const State = Schema.TaggedUnion({
    Idle: {},
    Arming: { startedAt: Schema.Finite },
    Holding: { revealedAt: Schema.Finite },
    Latched: { query: Schema.String },
    Committed: { reason: Schema.Literals(['tap', 'release', 'enter', 'click']) },
    Cancelled: { reason: Schema.Literals(['escape', 'blur', 'external']) },
});

const Event = Schema.TaggedUnion({
    Invoked: { at: Schema.Finite },
    ArmElapsed: { at: Schema.Finite },
    ModifierReleased: {},
    Typed: { text: Schema.String },
    QueryChanged: { query: Schema.String },
    LatchedExplicitly: {},
    Committed: { reason: Schema.Literals(['enter', 'click']) },
    Escaped: {},
    Blurred: {},
    Cancelled: {},
    Reset: {},
});

const isActive = State.isAnyOf(['Arming', 'Holding', 'Latched']);

const isPreHold = State.isAnyOf(['Idle', 'Arming']);

// --- [SERVICES] ------------------------------------------------------------------------

const readKeyboardMap = (keyboard: Keyboard): Effect.Effect<ReadonlyMap<string, string>> =>
    Effect.tryPromise({
        try: () => keyboard.getLayoutMap().then((resolved): ReadonlyMap<string, string> => resolved),
        catch: () => 'unavailable' as const,
    }).pipe(Effect.orElseSucceed(() => ASCII_LAYOUT));

class Layout extends Context.Service<
    Layout,
    {
        readonly map: Effect.Effect<ReadonlyMap<string, string>>;
        readonly character: (code: string) => Effect.Effect<Option.Option<string>>;
    }
>()('@rasm/web-ui/interaction/keyboard-session/Layout') {
    static readonly ascii: ReadonlyMap<string, string> = ASCII_LAYOUT;

    static readonly fromMap = (entries: ReadonlyMap<string, string>): Layer.Layer<Layout> =>
        Layer.succeed(Layout, {
            map: Effect.succeed(entries),
            character: (code) => Effect.succeed(Option.fromUndefinedOr(entries.get(code) ?? ASCII_LAYOUT.get(code))),
        });

    static readonly browser: Layer.Layer<Layout> = Layer.effect(
        Layout,
        Effect.gen(function* () {
            const cached = yield* Ref.make<ReadonlyMap<string, string>>(ASCII_LAYOUT);
            const keyboard = yield* Effect.suspend(() => Effect.succeed(Option.fromNullishOr(typeof navigator === 'undefined' ? undefined : navigator.keyboard)));
            yield* Option.match(keyboard, {
                onNone: () => Effect.void,
                onSome: Effect.fnUntraced(function* (host) {
                    yield* Ref.set(cached, yield* readKeyboardMap(host));
                    if (typeof host.addEventListener !== 'function') {
                        return;
                    }
                    const changes = yield* Effect.acquireRelease(Queue.unbounded<void>(), Queue.shutdown);
                    yield* Effect.acquireRelease(
                        Effect.sync(() => {
                            const listener = () => {
                                Queue.offerUnsafe(changes, undefined);
                            };
                            host.addEventListener('layoutchange', listener);
                            return listener;
                        }),
                        (listener) =>
                            Effect.sync(() => {
                                host.removeEventListener('layoutchange', listener);
                            }),
                    );
                    yield* Stream.fromQueue(changes).pipe(
                        Stream.runForEach(() => Effect.flatMap(readKeyboardMap(host), (next) => Ref.set(cached, next))),
                        Effect.forkScoped,
                    );
                }),
            });
            const map = Ref.get(cached);
            return {
                map,
                character: (code) => Effect.map(map, (resolved) => Option.fromUndefinedOr(resolved.get(code) ?? ASCII_LAYOUT.get(code))),
            };
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stay = (state: typeof State.Type, flags: Partial<Omit<Transition, 'state'>> = {}): Transition => ({
    state,
    reveal: flags.reveal ?? false,
    step: flags.step ?? false,
    arm: flags.arm ?? Option.none(),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const KeyboardSession = {
    Options,
    State,
    Event,
    Layout,
    initial: State.cases.Idle.make({}),
    transition: (state: typeof State.Type, event: typeof Event.Type, options: Options): Transition => {
        const delayMs = Duration.toMillis(options.armDelay);
        return Event.match(event, {
            Reset: () => stay(State.cases.Idle.make({})),
            Invoked: ({ at }) =>
                State.matchOrElse(
                    state,
                    {
                        Arming: ({ startedAt }) => (at - startedAt >= delayMs ? stay(State.cases.Holding.make({ revealedAt: at }), { reveal: true, step: true }) : stay(state, { step: true })),
                        Holding: () => stay(state, { step: true }),
                        Latched: () => stay(State.cases.Holding.make({ revealedAt: at }), { step: true }),
                    },
                    () => (delayMs <= 0 ? stay(State.cases.Holding.make({ revealedAt: at }), { reveal: true, step: true }) : stay(State.cases.Arming.make({ startedAt: at }), { step: true, arm: Option.some(options.armDelay) })),
                ),
            ArmElapsed: ({ at }) => State.matchOrElse(state, { Arming: () => stay(State.cases.Holding.make({ revealedAt: at }), { reveal: true }) }, () => stay(state)),
            ModifierReleased: () => State.matchOrElse(state, { Arming: () => stay(State.cases.Committed.make({ reason: 'tap' })), Holding: () => stay(State.cases.Committed.make({ reason: 'release' })) }, () => stay(state)),
            Typed: ({ text }) =>
                State.matchOrElse(
                    state,
                    {
                        Arming: () => stay(State.cases.Latched.make({ query: text }), { reveal: true }),
                        Holding: () => stay(State.cases.Latched.make({ query: text })),
                        Latched: ({ query }) => stay(State.cases.Latched.make({ query: `${query}${text}` })),
                    },
                    () => stay(state),
                ),
            QueryChanged: ({ query }) => State.matchOrElse(state, { Latched: () => stay(State.cases.Latched.make({ query })) }, () => stay(state)),
            LatchedExplicitly: () => {
                if (State.guards.Holding(state)) {
                    return stay(State.cases.Latched.make({ query: '' }));
                }
                return isPreHold(state) ? stay(State.cases.Latched.make({ query: '' }), { reveal: true }) : stay(state);
            },
            Committed: ({ reason }) => (isActive(state) ? stay(State.cases.Committed.make({ reason })) : stay(state)),
            Escaped: () => (isActive(state) ? stay(State.cases.Cancelled.make({ reason: 'escape' })) : stay(state)),
            Blurred: () => (isActive(state) ? stay(State.cases.Cancelled.make({ reason: 'blur' })) : stay(state)),
            Cancelled: () => (isActive(state) ? stay(State.cases.Cancelled.make({ reason: 'external' })) : stay(state)),
        });
    },
    modifiersHeld: (
        event: { readonly altKey: boolean; readonly ctrlKey: boolean; readonly metaKey: boolean; readonly shiftKey?: boolean | undefined },
        chord?: { readonly alt?: boolean | undefined; readonly ctrl?: boolean | undefined; readonly meta?: boolean | undefined; readonly shift?: boolean | undefined },
    ): boolean => (chord === undefined ? event.altKey || event.ctrlKey || event.metaKey : (chord.alt !== true || event.altKey) && (chord.ctrl !== true || event.ctrlKey) && (chord.meta !== true || event.metaKey) && (chord.shift !== true || event.shiftKey === true)),
    arm: (delay: Duration.Duration): Effect.Effect<typeof Event.Type> =>
        Effect.sleep(delay).pipe(
            Effect.andThen(Clock.currentTimeMillis),
            Effect.map((at) => Event.cases.ArmElapsed.make({ at })),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyboardSession };
