import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Duration, Effect, Exit, Metric, Option, Predicate, type Record, Stream, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type AttributeMap = Record.ReadonlyRecord<string, string>;

interface MetricDescriptor {
    readonly name: string;
    readonly description: string;
}

interface OperationMetricsOptions<C extends MetricDescriptor | undefined = undefined> {
    readonly duration: MetricDescriptor & { readonly boundaries?: readonly number[] | undefined };
    readonly count?: C;
    readonly attributes?: AttributeMap | undefined;
    readonly exitAttributes?: ((exit: Exit.Exit<unknown, unknown>) => AttributeMap) | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class OperationMetrics<Count extends Metric.Counter<number> | undefined = undefined> {
    // --- [CLASSIFICATION]

    static readonly defaultDurationBuckets = [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10] as const;

    static readonly errorType = (cause: Cause.Cause<unknown>): string => {
        if (Cause.hasInterruptsOnly(cause)) {
            return 'cancelled';
        }
        const value = cause.pipe(
            Cause.findErrorOption,
            Option.orElse(() => Option.getSuccess(Cause.findDefect(cause))),
            Option.getOrUndefined,
        );
        if (Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag)) {
            return value._tag;
        }
        return Error.isError(value) && String.isNonEmpty(value.name) ? value.name : ERROR_TYPE_VALUE_OTHER;
    };

    static readonly failureAttributes = (exit: Exit.Exit<unknown, unknown>): AttributeMap => (Exit.isSuccess(exit) ? {} : { [ATTR_ERROR_TYPE]: OperationMetrics.errorType(exit.cause) });

    // --- [CONSTRUCTORS]

    static make(options: OperationMetricsOptions<MetricDescriptor>): OperationMetrics<Metric.Counter<number>>;
    static make(options: OperationMetricsOptions<undefined>): OperationMetrics<undefined>;
    static make(options: OperationMetricsOptions<MetricDescriptor | undefined>): OperationMetrics<Metric.Counter<number> | undefined> {
        const duration = Metric.mapInput(
            Metric.histogram(options.duration.name, {
                description: options.duration.description,
                boundaries: options.duration.boundaries ?? OperationMetrics.defaultDurationBuckets,
            }),
            Duration.toSeconds,
        );
        const attributes = options.attributes ?? {};
        const exitAttributes = options.exitAttributes ?? OperationMetrics.failureAttributes;
        if (options.count !== undefined) {
            return new OperationMetrics(duration, Metric.counter(options.count.name, { description: options.count.description, incremental: true }), attributes, exitAttributes);
        }
        return new OperationMetrics(duration, undefined, attributes, exitAttributes);
    }

    readonly duration: Metric.Histogram<Duration.Duration>;
    readonly count: Count;
    readonly #attributes: AttributeMap;
    readonly #exitAttributes: (exit: Exit.Exit<unknown, unknown>) => AttributeMap;

    private constructor(duration: Metric.Histogram<Duration.Duration>, count: Count, attributes: AttributeMap, exitAttributes: (exit: Exit.Exit<unknown, unknown>) => AttributeMap) {
        this.duration = duration;
        this.count = count;
        this.#attributes = attributes;
        this.#exitAttributes = exitAttributes;
    }

    // --- [OPERATIONS]

    record(elapsed: Duration.Duration, exit: Exit.Exit<unknown, unknown>, attributes?: AttributeMap): Effect.Effect<void> {
        const merged = { ...this.#attributes, ...attributes, ...this.#exitAttributes(exit) };
        const recordDuration = Metric.update(Metric.withAttributes(this.duration, merged), elapsed);
        return this.count === undefined ? recordDuration : Effect.andThen(Metric.update(Metric.withAttributes(this.count, merged), 1), recordDuration);
    }

    measure<A, E, R>(effect: Effect.Effect<A, E, R>, attributes?: AttributeMap): Effect.Effect<A, E, R> {
        return Effect.uninterruptibleMask((restore) =>
            Effect.gen({ self: this }, function* () {
                const [elapsed, exit] = yield* restore(effect).pipe(Effect.exit, Effect.timed);
                yield* this.record(elapsed, exit, attributes);
                return yield* exit;
            }),
        );
    }

    measureStream<A, E, R>(stream: Stream.Stream<A, E, R>, attributes?: AttributeMap): Stream.Stream<A, E, R> {
        return Stream.unwrap(
            Clock.Clock.useSync((clock) => {
                const started = clock.monotonicTimeNanosUnsafe();
                return Stream.onExit(stream, (exit) => this.record(Duration.nanos(clock.monotonicTimeNanosUnsafe() - started), exit, attributes));
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OperationMetrics };
