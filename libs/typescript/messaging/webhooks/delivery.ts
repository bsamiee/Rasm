import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Duration, Effect, Formatter, type Metric, Option, Predicate, Result, type Schema, String } from 'effect';
import { Host } from 'effect/net';
import { PersistedQueue } from 'effect/persistence';

// --- [SERVICES] ------------------------------------------------------------------------

class Delivery {
    // --- [CONSTANTS]

    static readonly defaultUrl = 'https://webhook.local/';

    // --- [VALIDATION]

    static readonly #positiveIntegerPattern = /^[1-9]\d*$/u;

    static readonly parseOriginDomain = (raw: string): Option.Option<string> =>
        Result.getSuccess(Host.domainNameFromString(String.trim(raw))).pipe(
            Option.filter((domain) => domain !== '.'),
            Option.map(Host.toRelative),
        );

    static readonly parsePositiveInteger = (raw: string): Option.Option<number> => {
        const trimmed = String.trim(raw);
        return Delivery.#positiveIntegerPattern.test(trimmed) ? Option.liftPredicate(Number(trimmed), Number.isSafeInteger) : Option.none();
    };

    static readonly validateOriginDomain = (name: string, raw: string): Effect.Effect<string, Cause.IllegalArgumentError> => Effect.fromOption(Delivery.parseOriginDomain(raw), () => new Cause.IllegalArgumentError(`${name} must be a valid DNS name, received "${raw}"`));

    static readonly validatePositiveInteger = (name: string, value: number): Effect.Effect<number, Cause.IllegalArgumentError> => (Number.isSafeInteger(value) && value >= 1 ? Effect.succeed(value) : new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`));

    static readonly validateNonNegativeDuration = (name: string, input: Duration.Input | undefined, fallback: Duration.Duration): Effect.Effect<Duration.Duration, Cause.IllegalArgumentError> =>
        input === undefined
            ? Effect.succeed(fallback)
            : Duration.fromInput(input).pipe(
                  Option.filter(Predicate.not(Duration.isNegative)),
                  Effect.fromOption(() => new Cause.IllegalArgumentError(`${name} must be a non-negative duration, received ${Formatter.format(input)}`)),
              );

    // --- [CONSTRUCTORS]

    readonly messages: Metric.Counter<number>;
    readonly duration: Metric.Histogram<Duration.Duration>;
    readonly #operation: 'receive' | 'send';
    readonly #withSpan: <A, E, R>(self: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>;
    readonly #metrics: OperationMetrics<Metric.Counter<number>>;

    constructor(span: string, operation: 'receive' | 'send', messages: { readonly name: string; readonly description: string }, duration: { readonly name: string; readonly description: string }) {
        const attributes = { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: operation };
        this.#metrics = OperationMetrics.make({ duration, count: messages, attributes });
        this.messages = this.#metrics.count;
        this.duration = this.#metrics.duration;
        this.#operation = operation;
        this.#withSpan = Effect.withSpan(span, { attributes }, { captureStackTrace: false });
    }

    // --- [OPERATIONS]

    measure<A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> {
        return this.#metrics.measure(effect).pipe(this.#withSpan);
    }

    startWorkers<S extends Schema.Constraint, Item, E, R, EDL = never, RDL = never>(
        schema: S,
        toItem: (value: S['Type'], id: string) => Item,
        handle: (item: Item, attempts: number) => Effect.Effect<unknown, E, R>,
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & { readonly concurrency?: number | undefined; readonly onDeadLetter?: ((item: Item, cause: Cause.Cause<E>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined },
    ) {
        return Effect.gen({ self: this }, function* () {
            const { concurrency = 1, maxAttempts = 10, onDeadLetter, ...queueOptions } = options;
            yield* Delivery.validatePositiveInteger('concurrency', concurrency);
            yield* Delivery.validatePositiveInteger('maxAttempts', maxAttempts);
            const queue = yield* PersistedQueue.make({ ...queueOptions, maxAttempts, schema });
            const worker = queue
                .take((value, { id, attempts }) => {
                    const item = toItem(value, id);
                    const attempt = handle(item, attempts);
                    return onDeadLetter === undefined || attempts < maxAttempts ? attempt : Effect.onErrorIf(attempt, Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(onDeadLetter(item, cause, attempts), { log: 'Warn', message: `${queueOptions.name}: dead-letter handler failed` }));
                })
                .pipe(Effect.ignoreCause({ log: 'Warn', message: `${queueOptions.name}: webhook ${this.#operation} worker failed` }), Effect.forever);
            yield* Effect.replicateEffect(Effect.forkScoped(worker), concurrency, { discard: true });
            return queue;
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Delivery };
