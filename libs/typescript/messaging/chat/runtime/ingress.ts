import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME, METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Duration, Effect, Formatter, Layer, Option, Predicate, type Scope, type Types } from 'effect';
import { ChatEvent, ChatHandler } from 'effect/chat';
import { PersistedQueue, Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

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

// --- [CONSTANTS] -----------------------------------------------------------------------

const TELEMETRY_ATTRIBUTES = {
    [ATTR_MESSAGING_SYSTEM_NAME]: 'chat',
    [ATTR_MESSAGING_OPERATION_NAME]: 'process',
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Ingress<R = never> {
    // --- [METRICS]

    static readonly #operationMetrics = OperationMetrics.make({
        duration: { name: METRIC_MESSAGING_PROCESS_DURATION, description: 'Duration of chat event ingestion and processing in seconds', boundaries: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10] },
        count: { name: METRIC_MESSAGING_CLIENT_CONSUMED_MESSAGES, description: 'Number of chat events consumed' },
        attributes: TELEMETRY_ATTRIBUTES,
    });
    static readonly metrics = { consumedMessages: Ingress.#operationMetrics.count, processDuration: Ingress.#operationMetrics.duration };

    // --- [REFUSAL]

    static readonly refuse = (subject: string, cause: unknown): Effect.Effect<never, ChatHandler.NotAccepted> => Effect.logWarning('Chat event refused', cause).pipe(Effect.annotateLogs({ 'chat.refusal.subject': subject }), Effect.andThen(ChatHandler.NotAccepted.make()));

    // --- [CONSTRUCTORS]

    static make<E, RHandler, EDL = never, RDL = never, D extends Deduplicate | undefined = undefined, Q extends Queue<E, EDL, RDL> | undefined = undefined>(
        options: Options<E, RHandler, EDL, RDL, D, Q>,
    ): Effect.Effect<Ingress<HandlerServices<RHandler, Q>>, BuildError<D, Q>, DedupeServices<D> | QueueServices<RHandler, RDL, Q>>;
    static make<E, RHandler, EDL = never, RDL = never>(options: Options<E, RHandler, EDL, RDL>): Effect.Effect<Ingress<RHandler>, Cause.IllegalArgumentError, Persistence.BackingPersistence | PersistedQueue.PersistedQueueFactory | Scope.Scope | RHandler | RDL> {
        return Effect.gen(function* () {
            const { deduplicate, queue: queueOptions, handle } = options;
            const keyOf = deduplicate?.key ?? ChatEvent.dedupeKey;
            const dedupe = deduplicate === undefined ? undefined : yield* buildDeduplication(deduplicate);
            const dispatch = queueOptions === undefined ? (event: ChatEvent.ChatEvent) => handle(event, 1) : yield* startQueueWorkers(queueOptions, keyOf, handle, Ingress.#measure);
            return new Ingress<RHandler>((event) => {
                const key = keyOf(event);
                const run = Effect.gen(function* () {
                    if (dedupe !== undefined && (yield* dedupe.isSeen(key))) {
                        return;
                    }
                    yield* dispatch(event);
                    if (dedupe !== undefined) {
                        yield* dedupe.markSeen(key);
                    }
                });
                const tracked = queueOptions === undefined ? Ingress.#measure(event, run) : run.pipe(Effect.withSpan('Chat.ingress.enqueue', { attributes: { ...TELEMETRY_ATTRIBUTES, 'chat.platform': event.thread.platform, 'chat.event': event._tag } }, { captureStackTrace: false }));
                return tracked.pipe(Effect.catchCause((cause) => Ingress.refuse(key, Cause.pretty(cause))));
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

    static readonly #measure = <A, EA, RA>(event: ChatEvent.ChatEvent, effect: Effect.Effect<A, EA, RA>): Effect.Effect<A, EA, RA> =>
        Ingress.#operationMetrics.measure(effect, { 'chat.platform': event.thread.platform, 'chat.event': event._tag }).pipe(Effect.withSpan('Chat.ingress', { attributes: { ...TELEMETRY_ATTRIBUTES, 'chat.platform': event.thread.platform, 'chat.event': event._tag } }, { captureStackTrace: false }));

    readonly accept: (event: ChatEvent.ChatEvent) => Effect.Effect<void, ChatHandler.NotAccepted, R>;

    private constructor(accept: (event: ChatEvent.ChatEvent) => Effect.Effect<void, ChatHandler.NotAccepted, R>) {
        this.accept = accept;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const positiveInt = (name: string, value: number) => (Number.isSafeInteger(value) && value >= 1 ? Effect.succeed(value) : new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`));

const buildDeduplication = Effect.fnUntraced(function* ({ storeId, ttl: input }: Deduplicate) {
    const ttl =
        input === undefined
            ? Duration.hours(24)
            : yield* Duration.fromInput(input).pipe(
                  Option.filter(Predicate.not(Duration.isNegative)),
                  Effect.fromOption(() => new Cause.IllegalArgumentError(`deduplicate.ttl must be a non-negative duration, received ${Formatter.format(input)}`)),
              );
    const expires = Duration.isFinite(ttl) ? ttl : undefined;
    const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
    const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
    return {
        isSeen: (id: string) => store.get(id).pipe(Effect.mapBoth({ onSuccess: Predicate.isNotUndefined, onFailure: mapError })),
        markSeen: (id: string) => store.set(id, { seen: true }, expires).pipe(Effect.mapError(mapError)),
    };
});

const startQueueWorkers = Effect.fnUntraced(function* <E, R, EDL, RDL>(
    queueOptions: Queue<E, EDL, RDL>,
    keyOf: (event: ChatEvent.ChatEvent) => string,
    handle: (event: ChatEvent.ChatEvent, attempts: number) => Effect.Effect<unknown, E, R>,
    measure: <A, EA, RA>(event: ChatEvent.ChatEvent, effect: Effect.Effect<A, EA, RA>) => Effect.Effect<A, EA, RA>,
) {
    const { concurrency = 1, maxAttempts = 10, onDeadLetter, ...persistedOptions } = queueOptions;
    yield* Effect.all([positiveInt('queue.concurrency', concurrency), positiveInt('queue.maxAttempts', maxAttempts)]);
    const persisted = yield* PersistedQueue.make({ ...persistedOptions, maxAttempts, schema: ChatEvent.ChatEvent });
    const worker = persisted
        .take((event, { attempts }) => {
            const attempt = measure(event, handle(event, attempts));
            return onDeadLetter === undefined || attempts < maxAttempts ? attempt : Effect.onErrorIf(attempt, Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(onDeadLetter(event, cause, attempts), { log: 'Warn', message: `${persistedOptions.name}: dead-letter handler failed` }));
        })
        .pipe(Effect.ignoreCause({ log: 'Warn', message: `${persistedOptions.name}: chat ingress worker failed` }), Effect.forever);
    yield* worker.pipe(Effect.forkScoped, Effect.replicateEffect(concurrency, { discard: true }));
    return (event: ChatEvent.ChatEvent) => persisted.offer(event, { id: keyOf(event) }).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, persistedOptions.name)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ingress };
