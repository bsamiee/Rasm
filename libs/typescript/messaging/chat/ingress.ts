import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Duration, Effect, Formatter, Layer, Option, Predicate, Record, Schema, type Scope, TxHashSet, type Types } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';
import { PersistedQueue, type Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/errors';
import { BackingStore } from '#/store';

// --- [TYPES] ---------------------------------------------------------------------------

interface Deduplicate {
    readonly storeId: string;
    readonly ttl?: Duration.Input | undefined;
    readonly key?: ((event: ChatEvent.ChatEvent) => string) | undefined;
}
type Queue<E, EDL, RDL> = Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
    readonly concurrency?: number | undefined;
    readonly onDeadLetter?: ((event: ChatEvent.ChatEvent, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
};
interface Options<E, R, EDL = never, RDL = never, D extends Deduplicate | undefined = Deduplicate | undefined, Q extends Queue<E, EDL, RDL> | undefined = Queue<E, EDL, RDL> | undefined> {
    readonly handle: (event: ChatEvent.ChatEvent, attempts: number) => Effect.Effect<unknown, E, R>;
    readonly deduplicate?: D;
    readonly queue?: Q;
    readonly deliverSelf?: boolean | undefined;
}
type DedupeServices<D> = [D] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope;
type QueueServices<R, RDL, Q> = [Q] extends [undefined] ? never : PersistedQueue.PersistedQueueFactory | Scope.Scope | R | RDL;
type BuildError<D, Q> = [D | Q] extends [undefined] ? never : Cause.IllegalArgumentError;
type HandlerServices<R, Q> = [Q] extends [undefined] ? R : never;

// --- [MODELS] --------------------------------------------------------------------------

class SeenMarker extends Schema.Opaque<SeenMarker>()(Schema.Struct({ seen: Schema.Literal(true) })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Ingress<R = never> {
    // --- [METRICS]

    static readonly metrics = OperationMetrics.make({
        duration: { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of chat event ingestion and processing in seconds', boundaries: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10] },
        count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of chat events consumed' },
        attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'chat', [ATTR_MESSAGING_OPERATION_NAME]: 'process' },
    });

    static readonly #trace =
        (event: ChatEvent.ChatEvent, span: string) =>
        <A, EA, RA>(effect: Effect.Effect<A, EA, RA>): Effect.Effect<A, EA, RA> =>
            effect.pipe(Effect.withSpan(span, { attributes: { ...Ingress.metrics.attributes, 'chat.platform': event.thread.platform, 'chat.event': event._tag } }, { captureStackTrace: false }));

    // --- [REFUSAL]

    static readonly refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', cause).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(ChatHandler.NotAccepted.make()));

    // --- [CONSTRUCTORS]

    static make<E, RHandler, EDL = never, RDL = never, D extends Deduplicate | undefined = undefined, Q extends Queue<E, EDL, RDL> | undefined = undefined>(
        options: Options<E, RHandler, EDL, RDL, D, Q>,
    ): Effect.Effect<Ingress<HandlerServices<RHandler, Q>>, BuildError<D, Q>, DedupeServices<D> | QueueServices<RHandler, RDL, Q>>;
    static make<E, RHandler, EDL = never, RDL = never>({ deduplicate, queue, handle }: Options<E, RHandler, EDL, RDL>) {
        return Effect.gen(function* () {
            const keyOf = deduplicate?.key ?? ChatEvent.dedupeKey;
            const measure =
                (event: ChatEvent.ChatEvent) =>
                <A, EA, RA>(effect: Effect.Effect<A, EA, RA>) =>
                    Ingress.metrics.measure(effect, { 'chat.platform': event.thread.platform, 'chat.event': event._tag }).pipe(Ingress.#trace(event, 'Chat.ingress'));
            const seen = yield* Option.fromUndefinedOr(deduplicate).pipe(
                Option.map(
                    Effect.fnUntraced(function* ({ storeId, ttl }: Deduplicate) {
                        const expires = yield* Duration.fromInput(ttl ?? Duration.hours(24)).pipe(
                            Option.filter(Predicate.not(Duration.isNegative)),
                            Effect.fromOption(() => new Cause.IllegalArgumentError(`deduplicate.ttl must be a non-negative duration, received ${Formatter.format(ttl)}`)),
                        );
                        return { store: yield* BackingStore.open(storeId, SeenMarker), inFlight: yield* TxHashSet.empty<string>(), expires: expires.pipe(Option.liftPredicate(Duration.isFinite), Option.getOrUndefined) };
                    }),
                ),
                Effect.transposeOption,
            );
            const dispatch: (event: ChatEvent.ChatEvent) => Effect.Effect<unknown, E | ChatRuntimeError, RHandler> = yield* Option.fromUndefinedOr(queue).pipe(
                Option.map(
                    Effect.fnUntraced(function* ({ concurrency = 1, maxAttempts = 10, onDeadLetter, ...persistedOptions }: Queue<E, EDL, RDL>) {
                        yield* Effect.forEach(Record.toEntries({ 'queue.concurrency': concurrency, 'queue.maxAttempts': maxAttempts }), ([name, value]) => Effect.when(new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`), Effect.succeed(!Number.isSafeInteger(value) || value < 1)));
                        const persisted = yield* PersistedQueue.make({ ...persistedOptions, maxAttempts, schema: ChatEvent.ChatEvent });
                        yield* persisted
                            .take((event, { attempts }) => {
                                const attempt = handle(event, attempts).pipe(measure(event));
                                return onDeadLetter === undefined || attempts < maxAttempts
                                    ? attempt
                                    : Effect.onErrorIf(attempt, Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(onDeadLetter(event, cause, attempts), { log: 'Warn', message: `${persistedOptions.name}: dead-letter handler failed` }));
                            })
                            .pipe(Effect.ignoreCause({ log: 'Warn', message: `${persistedOptions.name}: chat ingress worker failed` }), Effect.forever, Effect.forkScoped, Effect.replicateEffect(concurrency, { discard: true }));
                        return (event: ChatEvent.ChatEvent) => persisted.offer(event, { id: keyOf(event) }).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, persistedOptions.name)));
                    }),
                ),
                Effect.transposeOption,
                Effect.map(Option.getOrElse(() => (event: ChatEvent.ChatEvent) => handle(event, 1))),
            );
            return new Ingress<RHandler>((event) => {
                const key = keyOf(event);
                return Option.match(seen, {
                    onNone: () => dispatch(event),
                    onSome: ({ store, inFlight, expires }) =>
                        Effect.acquireRelease(
                            inFlight.pipe(
                                TxHashSet.has(key),
                                Effect.flatMap((active) => inFlight.pipe(TxHashSet.add(key), Effect.when(Effect.succeed(!active)))),
                                Effect.map(Option.isSome),
                                Effect.tx,
                            ),
                            (claimed) => inFlight.pipe(TxHashSet.remove(key), Effect.when(Effect.succeed(claimed))),
                        ).pipe(
                            Effect.flatMap((claimed) =>
                                dispatch(event).pipe(
                                    Effect.tap(() => store.set(key, { seen: true }, expires)),
                                    Effect.when(store.get(key).pipe(Effect.map(Option.isNone))),
                                    Effect.when(Effect.succeed(claimed)),
                                ),
                            ),
                            Effect.scoped,
                        ),
                }).pipe(
                    Effect.asVoid,
                    queue === undefined ? measure(event) : Ingress.#trace(event, 'Chat.ingress.enqueue'),
                    Effect.catchCause((cause) => Ingress.refuse(key, Cause.pretty(cause))),
                );
            });
        });
    }

    static layer<E, RHandler, EDL = never, RDL = never, D extends Deduplicate | undefined = undefined, Q extends Queue<E, EDL, RDL> | undefined = undefined>(
        options: Options<E, RHandler, EDL, RDL, D, Q>,
    ): Layer.Layer<ChatHandler.ChatHandler, BuildError<D, Q>, Exclude<DedupeServices<D> | QueueServices<RHandler, RDL, Q> | HandlerServices<RHandler, Q>, Scope.Scope>> {
        return Ingress.make(options).pipe(
            Effect.map((ingress) => ChatHandler.layer((event) => ingress.accept(event), { deliverSelf: options.deliverSelf })),
            Layer.unwrap,
        );
    }

    // --- [INSTANCE]

    readonly accept: (event: ChatEvent.ChatEvent) => Effect.Effect<void, ChatHandler.NotAccepted, R>;

    private constructor(accept: (event: ChatEvent.ChatEvent) => Effect.Effect<void, ChatHandler.NotAccepted, R>) {
        this.accept = accept;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress };
