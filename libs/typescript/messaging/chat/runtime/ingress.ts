import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Duration, Effect, Formatter, Layer, type Metric, Option, Predicate, type Scope, type Types } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';
import { PersistedQueue, Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface DeduplicationOptions {
    readonly storeId: string;
    readonly ttl?: Duration.Input | undefined;
    readonly key?: ((event: ChatEvent.ChatEvent) => string) | undefined;
}

type QueueOptions<E, EDL, RDL> = Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
    readonly concurrency?: number | undefined;
    readonly onDeadLetter?: ((event: ChatEvent.ChatEvent, cause: Cause.Cause<Types.NoInfer<E>>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
};

interface IngressOptions<E, R, EDL = never, RDL = never, D extends DeduplicationOptions | undefined = DeduplicationOptions | undefined, Q extends QueueOptions<E, EDL, RDL> | undefined = QueueOptions<E, EDL, RDL> | undefined> {
    readonly handle: (event: ChatEvent.ChatEvent, attempts: number) => Effect.Effect<unknown, E, R>;
    readonly deduplicate?: D;
    readonly queue?: Q;
    readonly deliverSelf?: boolean | undefined;
}

type DeduplicationServices<D> = [D] extends [undefined] ? never : Persistence.BackingPersistence | Scope.Scope;
type QueueServices<R, RDL, Q> = [Q] extends [undefined] ? never : PersistedQueue.PersistedQueueFactory | Scope.Scope | R | RDL;
type BuildError<D, Q> = [D | Q] extends [undefined] ? never : Cause.IllegalArgumentError;
type HandlerServices<R, Q> = [Q] extends [undefined] ? R : never;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TELEMETRY_ATTRIBUTES = {
    [ATTR_MESSAGING_SYSTEM_NAME]: 'chat',
    [ATTR_MESSAGING_OPERATION_NAME]: 'process',
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Ingress<R = never> {
    // --- [METRICS]

    static readonly #operationMetrics = OperationMetrics.make({
        duration: {
            name: METRIC_MESSAGING_PROCESS_DURATION,
            description: 'Duration of chat event ingestion and processing in seconds',
            boundaries: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10],
        },
        count: {
            name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES,
            description: 'Number of chat events consumed',
        },
        attributes: TELEMETRY_ATTRIBUTES,
    });

    static readonly metrics: { readonly consumedMessages: Metric.Counter<number>; readonly processDuration: Metric.Histogram<Duration.Duration> } = {
        consumedMessages: Ingress.#operationMetrics.count,
        processDuration: Ingress.#operationMetrics.duration,
    };

    // --- [REFUSAL]

    static readonly refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', cause).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(Effect.fail(ChatHandler.NotAccepted.make())));

    // --- [CONSTRUCTORS]

    static make<E, RHandler, EDL = never, RDL = never, D extends DeduplicationOptions | undefined = undefined, Q extends QueueOptions<E, EDL, RDL> | undefined = undefined>(
        options: IngressOptions<E, RHandler, EDL, RDL, D, Q>,
    ): Effect.Effect<Ingress<HandlerServices<RHandler, Q>>, BuildError<D, Q>, DeduplicationServices<D> | QueueServices<RHandler, RDL, Q>>;
    static make<E, RHandler, EDL = never, RDL = never>(options: IngressOptions<E, RHandler, EDL, RDL>): Effect.Effect<Ingress<RHandler>, Cause.IllegalArgumentError, Persistence.BackingPersistence | PersistedQueue.PersistedQueueFactory | Scope.Scope | RHandler | RDL> {
        return Effect.gen(function* () {
            const { deduplicate, queue: queueOptions, handle } = options;
            const keyOf = deduplicate?.key ?? ChatEvent.dedupeKey;
            const deduplication = deduplicate === undefined ? undefined : yield* buildDeduplication(deduplicate);
            const dispatch = queueOptions === undefined ? (event: ChatEvent.ChatEvent) => handle(event, 1) : yield* startQueueWorkers(queueOptions, keyOf, handle, Ingress.#measureEvent);
            const isQueued = queueOptions !== undefined;
            return new Ingress<RHandler>((event) => {
                const key = keyOf(event);
                const run = Effect.gen(function* () {
                    if (deduplication !== undefined && (yield* deduplication.isSeen(key))) {
                        return;
                    }
                    yield* dispatch(event);
                    if (deduplication !== undefined) {
                        yield* deduplication.markSeen(key);
                    }
                });
                const tracked = isQueued ? run.pipe(Effect.withSpan('Chat.ingress.enqueue', { attributes: { ...TELEMETRY_ATTRIBUTES, 'chat.platform': event.thread.platform, 'chat.event': event._tag } }, { captureStackTrace: false })) : Ingress.#measureEvent(event, run);
                return tracked.pipe(Effect.catchCause((cause) => Ingress.refuse(key, Cause.pretty(cause))));
            });
        });
    }

    static layer<E, RHandler, EDL = never, RDL = never, D extends DeduplicationOptions | undefined = undefined, Q extends QueueOptions<E, EDL, RDL> | undefined = undefined>(
        options: IngressOptions<E, RHandler, EDL, RDL, D, Q>,
    ): Layer.Layer<ChatHandler.ChatHandler, BuildError<D, Q>, Exclude<DeduplicationServices<D> | QueueServices<RHandler, RDL, Q> | HandlerServices<RHandler, Q>, Scope.Scope>> {
        return Ingress.make(options).pipe(
            Effect.map((ingress) => ChatHandler.layer((event) => ingress.accept(event), { deliverSelf: options.deliverSelf })),
            Layer.unwrap,
        );
    }

    static readonly #measureEvent = <A, EA, RA>(event: ChatEvent.ChatEvent, effect: Effect.Effect<A, EA, RA>): Effect.Effect<A, EA, RA> =>
        Ingress.#operationMetrics.measure(effect, { 'chat.platform': event.thread.platform, 'chat.event': event._tag }).pipe(Effect.withSpan('Chat.ingress', { attributes: { ...TELEMETRY_ATTRIBUTES, 'chat.platform': event.thread.platform, 'chat.event': event._tag } }, { captureStackTrace: false }));

    readonly accept: (event: ChatEvent.ChatEvent) => Effect.Effect<void, ChatHandler.NotAccepted, R>;

    private constructor(accept: (event: ChatEvent.ChatEvent) => Effect.Effect<void, ChatHandler.NotAccepted, R>) {
        this.accept = accept;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const validatePositiveInteger = (name: string, value: number): Effect.Effect<number, Cause.IllegalArgumentError> => (Number.isSafeInteger(value) && value >= 1 ? Effect.succeed(value) : Effect.fail(new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`)));

const validateNonNegativeDuration = (name: string, input: Duration.Input | undefined, fallback: Duration.Duration): Effect.Effect<Duration.Duration, Cause.IllegalArgumentError> =>
    input === undefined
        ? Effect.succeed(fallback)
        : Duration.fromInput(input).pipe(
              Option.filter(Predicate.not(Duration.isNegative)),
              Effect.fromOption(() => new Cause.IllegalArgumentError(`${name} must be a non-negative duration, received ${Formatter.format(input)}`)),
          );

const buildDeduplication = Effect.fnUntraced(function* (deduplicate: DeduplicationOptions) {
    const ttl = yield* validateNonNegativeDuration('deduplicate.ttl', deduplicate.ttl, Duration.hours(24));
    const expires = Duration.isFinite(ttl) ? ttl : undefined;
    const store = yield* (yield* Persistence.BackingPersistence).make(deduplicate.storeId);
    const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, deduplicate.storeId);
    return {
        isSeen: (id: string) => store.get(id).pipe(Effect.mapBoth({ onSuccess: Predicate.isNotUndefined, onFailure: mapError })),
        markSeen: (id: string) => store.set(id, { seen: true }, expires).pipe(Effect.mapError(mapError)),
    };
});

const startQueueWorkers = Effect.fnUntraced(function* <E, R, EDL, RDL>(
    queueOptions: QueueOptions<E, EDL, RDL>,
    keyOf: (event: ChatEvent.ChatEvent) => string,
    handle: (event: ChatEvent.ChatEvent, attempts: number) => Effect.Effect<unknown, E, R>,
    measure: <A, EA, RA>(event: ChatEvent.ChatEvent, effect: Effect.Effect<A, EA, RA>) => Effect.Effect<A, EA, RA>,
) {
    const { concurrency = 1, maxAttempts = 10, onDeadLetter, ...persistedOptions } = queueOptions;
    yield* validatePositiveInteger('queue.concurrency', concurrency);
    yield* validatePositiveInteger('queue.maxAttempts', maxAttempts);
    const persisted = yield* PersistedQueue.make({ ...persistedOptions, maxAttempts, schema: ChatEvent.ChatEvent });
    const runAttempt = (event: ChatEvent.ChatEvent, attempts: number) => {
        const attempt = measure(event, handle(event, attempts));
        if (onDeadLetter === undefined || attempts < maxAttempts) {
            return attempt;
        }
        return Effect.onErrorIf(attempt, Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(onDeadLetter(event, cause, attempts), { log: 'Warn', message: `${persistedOptions.name}: dead-letter handler failed` }));
    };
    const worker = persisted.take((event, { attempts }) => runAttempt(event, attempts)).pipe(Effect.ignoreCause({ log: 'Warn', message: `${persistedOptions.name}: chat ingress worker failed` }), Effect.forever);
    yield* worker.pipe(Effect.forkScoped, Effect.replicateEffect(concurrency, { discard: true }));
    return (event: ChatEvent.ChatEvent) => persisted.offer(event, { id: keyOf(event) }).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, persistedOptions.name)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress, type DeduplicationOptions, type IngressOptions, type QueueOptions };
