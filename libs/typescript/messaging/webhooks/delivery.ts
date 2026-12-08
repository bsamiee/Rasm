import { ATTR_MESSAGING_OPERATION_NAME, ATTR_MESSAGING_SYSTEM_NAME } from '@opentelemetry/semantic-conventions/incubating';
import { OperationMetrics } from '@rasm/telemetry/operation-metrics';
import { Cause, Data, DateTime, Duration, Effect, Formatter, type Metric, Option, Predicate, Result, Schema, String } from 'effect';
import { Host } from 'effect/net';
import { PersistedQueue } from 'effect/persistence';
import { WebhookError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

class Delivery extends Data.Class<{
    readonly operation: 'receive' | 'send';
    readonly span: string;
    readonly metrics: OperationMetrics<Metric.Counter<number>>;
}> {
    // --- [VALIDATION]

    static readonly defaultUrl = 'https://webhook.local/';

    static readonly parseOriginDomain = (raw: string): Option.Option<string> =>
        Result.getSuccess(Host.domainNameFromString(String.trim(raw))).pipe(
            Option.filter((domain) => domain !== '.'),
            Option.map(Host.toRelative),
        );

    static readonly parsePositiveInteger = (raw: string): Option.Option<number> => Option.liftPredicate(String.trim(raw), (text) => /^[1-9]\d*$/u.test(text)).pipe(Option.map(Number), Option.filter(Number.isSafeInteger));

    static readonly validateOriginDomain = (name: string, raw: string): Effect.Effect<string, Cause.IllegalArgumentError> => Effect.fromOption(Delivery.parseOriginDomain(raw), () => new Cause.IllegalArgumentError(`${name} must be a valid DNS name, received "${raw}"`));

    static readonly validatePositiveInteger = (name: string, value: number): Effect.Effect<number, Cause.IllegalArgumentError> => Effect.when(new Cause.IllegalArgumentError(`${name} must be an integer >= 1, received ${value}`), Effect.succeed(!Number.isSafeInteger(value) || value < 1)).pipe(Effect.as(value));

    static readonly validateNonNegativeDuration = (name: string, input: Duration.Input | undefined, fallback: Duration.Duration): Effect.Effect<Duration.Duration, Cause.IllegalArgumentError> =>
        Duration.fromInput(input ?? fallback).pipe(
            Option.filter(Predicate.not(Duration.isNegative)),
            Effect.fromOption(() => new Cause.IllegalArgumentError(`${name} must be a non-negative duration, received ${Formatter.format(input)}`)),
        );

    static readonly rejectStale = (now: DateTime.Utc, tolerance: Duration.Duration, subject: string) => (timestamp: Option.Option<DateTime.Utc>) =>
        timestamp.pipe(
            Option.map(DateTime.distance(now)),
            Option.map(Duration.abs),
            Option.filter(Duration.isGreaterThan(tolerance)),
            Option.map((skew) => WebhookError.of({ _tag: 'Stale', skew }, subject)()),
            Effect.transposeOption,
        );

    // --- [CONSTRUCTORS]

    static readonly make = ({ operation, span, count, duration }: Pick<Delivery, 'operation' | 'span'> & Record<'count' | 'duration', NonNullable<Parameters<typeof OperationMetrics.make>[0]['count']>>) =>
        new Delivery({
            operation,
            span,
            metrics: OperationMetrics.make({
                duration: { ...duration, boundaries: [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10] },
                count,
                attributes: { [ATTR_MESSAGING_SYSTEM_NAME]: 'webhook', [ATTR_MESSAGING_OPERATION_NAME]: operation },
            }),
        });

    // --- [OPERATIONS]

    measure<A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> {
        return this.metrics.measure(effect).pipe(Effect.withSpan(this.span, { attributes: this.metrics.attributes }, { captureStackTrace: false }));
    }

    startWorkers<Fields extends Schema.Struct.Fields, E, R, EDL = never, RDL = never>({
        fields,
        handle,
        concurrency = 1,
        maxAttempts = 10,
        onDeadLetter,
        ...options
    }: Omit<Parameters<typeof PersistedQueue.make>[0], 'schema'> & {
        readonly fields: Fields;
        readonly handle: (item: Schema.Struct.Type<Fields> & { readonly id: string }, attempts: number) => Effect.Effect<unknown, E, R>;
        readonly concurrency?: number | undefined;
        readonly onDeadLetter?: ((item: Schema.Struct.Type<Fields> & { readonly id: string }, cause: Cause.Cause<E>, attempts: number) => Effect.Effect<unknown, EDL, RDL>) | undefined;
    }) {
        return Effect.gen({ self: this }, function* () {
            yield* Effect.all([Delivery.validatePositiveInteger('concurrency', concurrency), Delivery.validatePositiveInteger('maxAttempts', maxAttempts)]);
            const queue = yield* PersistedQueue.make({ ...options, maxAttempts, schema: Schema.Struct(fields) });
            yield* queue
                .take((value, { id, attempts }) => {
                    const item = { ...value, id };
                    return onDeadLetter === undefined || attempts < maxAttempts
                        ? handle(item, attempts)
                        : Effect.onErrorIf(handle(item, attempts), Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(onDeadLetter(item, cause, attempts), { log: 'Warn', message: `${options.name}: dead-letter handler failed` }));
                })
                .pipe(Effect.ignoreCause({ log: 'Warn', message: `${options.name}: webhook ${this.operation} worker failed` }), Effect.forever, Effect.forkScoped, Effect.replicateEffect(concurrency, { discard: true }));
            return queue;
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Delivery };
