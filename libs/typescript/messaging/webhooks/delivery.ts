import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { Cause, Duration, Effect, Exit, Formatter, Metric, Option, Predicate, Result, type Schema, String } from 'effect';
import { Host } from 'effect/net';
import { PersistedQueue } from 'effect/persistence';

// --- [CONSTANTS] -----------------------------------------------------------------------

const positiveIntPattern = /^[1-9]\d*$/u;

// --- [SERVICES] ------------------------------------------------------------------------

class Delivery {
    // --- [PARSING]

    static readonly defaultUrl = 'https://webhook.local/';

    static readonly parseOriginDomain = (raw: string): Option.Option<string> => {
        const parsed = Host.domainNameFromString(String.trim(raw));
        return Result.isSuccess(parsed) && parsed.success !== '.' ? Option.some(Host.toRelative(parsed.success)) : Option.none();
    };

    static readonly parsePositiveInt = (raw: string): Option.Option<number> => {
        const trimmed = String.trim(raw);
        return positiveIntPattern.test(trimmed) ? Option.filter(Option.some(Number(trimmed)), Number.isSafeInteger) : Option.none();
    };

    static readonly positiveInteger = (name: string, value: number): Effect.Effect<number, Cause.IllegalArgumentError> => (Number.isSafeInteger(value) && value >= 1 ? Effect.succeed(value) : new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`));

    static readonly nonNegativeDuration = (name: string, input: Duration.Input | undefined, fallback: Duration.Duration): Effect.Effect<Duration.Duration, Cause.IllegalArgumentError> =>
        input === undefined
            ? Effect.succeed(fallback)
            : Duration.fromInput(input).pipe(
                  Option.filter(Duration.isGreaterThanOrEqualTo(Duration.zero)),
                  Effect.fromOption(() => new Cause.IllegalArgumentError(`${name} must be a non-negative duration, received ${Formatter.format(input)}`)),
              );

    // --- [INSTANCE]

    readonly messages: Metric.Counter<number>;
    readonly duration: Metric.Histogram<Duration.Duration>;
    readonly #operation: 'receive' | 'send';
    readonly #withSpan: <A, E, R>(self: Effect.Effect<A, E, R>) => Effect.Effect<A, E, R>;
    readonly #messages: Metric.Metric<number, Metric.CounterState<number>>;
    readonly #duration: Metric.Metric<Duration.Duration, Metric.HistogramState>;

    constructor(span: string, operation: 'receive' | 'send', messages: { readonly name: string; readonly description: string }, duration: { readonly name: string; readonly description: string }) {
        const attributes = { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: operation };
        this.messages = Metric.counter(messages.name, { description: messages.description, incremental: true });
        this.duration = Metric.mapInput(Metric.histogram(duration.name, { description: duration.description, boundaries: [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10] }), Duration.toSeconds);
        this.#operation = operation;
        this.#withSpan = Effect.withSpan(span, { attributes }, { captureStackTrace: false });
        this.#messages = Metric.withAttributes(this.messages, attributes);
        this.#duration = Metric.withAttributes(this.duration, attributes);
    }

    measure<A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> {
        return Effect.clockWith((clock) => {
            const start = clock.monotonicTimeNanosUnsafe();
            return Effect.onExit(effect, (exit) => {
                const record = Effect.andThen(Metric.update(this.#messages, 1), Metric.update(this.#duration, Duration.nanos(clock.monotonicTimeNanosUnsafe() - start)));
                if (Exit.isSuccess(exit)) {
                    return record;
                }
                const cancelled = Cause.hasInterruptsOnly(exit.cause);
                const squashed = cancelled ? undefined : Cause.squash(exit.cause);
                const tag = Predicate.hasProperty(squashed, '_tag') && Predicate.isString(squashed._tag) ? squashed._tag : ERROR_TYPE_VALUE_OTHER;
                return Effect.updateService(record, Metric.CurrentMetricAttributes, (current) => ({ ...current, [ATTR_ERROR_TYPE]: cancelled ? 'cancelled' : tag }));
            });
        }).pipe(this.#withSpan);
    }

    workers<S extends Schema.Constraint, Item, E, R, EDL = never, RDL = never>(
        schema: S,
        toItem: (value: S['Type'], id: string) => Item,
        handle: (item: Item, attempts: number) => Effect.Effect<unknown, E, R>,
        options: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & { readonly concurrency?: number | undefined; readonly onDeadLetter?: ((item: Item, cause: Cause.Cause<E>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined },
    ) {
        return Effect.gen({ self: this }, function* () {
            const { concurrency = 1, maxAttempts = 10, onDeadLetter, ...queueOptions } = options;
            yield* Delivery.positiveInteger('concurrency', concurrency);
            yield* Delivery.positiveInteger('maxAttempts', maxAttempts);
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
