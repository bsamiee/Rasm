import { Array, Clock, Duration, Effect, Option, Record, Ref, Schema, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASCII_LAYOUT: ReadonlyMap<string, string> = new Map([
    ...Array.makeBy(26, (offset) => [`Key${String.fromCharCode(65 + offset)}`, String.fromCharCode(97 + offset)] as const),
    ...Array.makeBy(10, (digit) => [`Digit${digit}`, `${digit}`] as const),
    ...Record.toEntries({ Minus: '-', Equal: '=', BracketLeft: '[', BracketRight: ']', Backslash: '\\', Semicolon: ';', Quote: "'", Backquote: '`', Comma: ',', Period: '.', Slash: '/', Space: ' ' }),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const stay = (state: typeof State.Type, flags: { readonly reveal?: boolean | undefined; readonly step?: boolean | undefined; readonly arm?: Option.Option<Duration.Duration> | undefined } = {}) => ({ state, reveal: flags.reveal ?? false, step: flags.step ?? false, arm: flags.arm ?? Option.none<Duration.Duration>() });

// --- [COMPOSITION] ---------------------------------------------------------------------

const KeyboardSession = {
    Options,
    State,
    Event,
    initial: State.cases.Idle.make({}),
    transition: (state: typeof State.Type, event: typeof Event.Type, options: Options) => {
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
            ArmElapsed: ({ at }) => State.matchOrElse(state, { Arming: ({ startedAt }) => (at - startedAt >= delayMs ? stay(State.cases.Holding.make({ revealedAt: at }), { reveal: true }) : stay(state)) }, () => stay(state)),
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
            LatchedExplicitly: () =>
                State.matchOrElse(
                    state,
                    {
                        Holding: () => stay(State.cases.Latched.make({ query: '' })),
                        Idle: () => stay(State.cases.Latched.make({ query: '' }), { reveal: true }),
                        Arming: () => stay(State.cases.Latched.make({ query: '' }), { reveal: true }),
                    },
                    () => stay(state),
                ),
            Committed: ({ reason }) => (isActive(state) ? stay(State.cases.Committed.make({ reason })) : stay(state)),
            Escaped: () => (isActive(state) ? stay(State.cases.Cancelled.make({ reason: 'escape' })) : stay(state)),
            Blurred: () => (isActive(state) ? stay(State.cases.Cancelled.make({ reason: 'blur' })) : stay(state)),
            Cancelled: () => (isActive(state) ? stay(State.cases.Cancelled.make({ reason: 'external' })) : stay(state)),
        });
    },
    modifiersHeld: (
        event: { readonly altKey: boolean; readonly ctrlKey: boolean; readonly metaKey: boolean; readonly shiftKey?: boolean | undefined },
        chord?: { readonly alt?: boolean | undefined; readonly ctrl?: boolean | undefined; readonly meta?: boolean | undefined; readonly shift?: boolean | undefined },
    ): boolean =>
        chord === undefined
            ? event.altKey || event.ctrlKey || event.metaKey
            : (chord.alt === true || chord.ctrl === true || chord.meta === true || chord.shift === true) && (chord.alt !== true || event.altKey) && (chord.ctrl !== true || event.ctrlKey) && (chord.meta !== true || event.metaKey) && (chord.shift !== true || event.shiftKey === true),
    arm: (delay: Duration.Duration): Effect.Effect<typeof Event.Type> =>
        Effect.sleep(delay).pipe(
            Effect.andThen(Clock.currentTimeMillis),
            Effect.map((at) => Event.cases.ArmElapsed.make({ at })),
        ),
    layout: (source: ReadonlyMap<string, string> | (Pick<EventTarget, 'addEventListener' | 'removeEventListener'> & { readonly getLayoutMap: () => Promise<ReadonlyMap<string, string>> }) = (typeof navigator === 'undefined' ? undefined : navigator.keyboard) ?? ASCII_LAYOUT) =>
        ('getLayoutMap' in source
            ? Effect.gen(function* () {
                  const read = Effect.promise(() => Promise.try(() => source.getLayoutMap()).catch(() => ASCII_LAYOUT)).pipe(Effect.map((map) => (map.size === 0 ? ASCII_LAYOUT : map)));
                  const cached = yield* Ref.make(yield* read);
                  yield* Stream.fromEventListener(source, 'layoutchange').pipe(
                      Stream.runForEach(() => Effect.flatMap(read, (next) => Ref.set(cached, next))),
                      Effect.forkScoped({ startImmediately: true }),
                  );
                  return { map: Ref.get(cached) };
              })
            : Effect.succeed({ map: Effect.succeed(source) })
        ).pipe(Effect.map(({ map }) => ({ map, character: (code: string) => Effect.map(map, (resolved) => Option.fromUndefinedOr(resolved.get(code) ?? ASCII_LAYOUT.get(code))) }))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyboardSession };
