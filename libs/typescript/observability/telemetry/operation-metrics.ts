import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Duration, Effect, Exit, Metric, Option, Predicate, Result, Stream, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface MetricDescriptor {
    readonly name: string;
    readonly description?: string | undefined;
}

interface OperationMetricsOptions {
    readonly duration: MetricDescriptor & { readonly boundaries: readonly number[] };
    readonly count?: MetricDescriptor | undefined;
    readonly attributes?: Metric.Metric.AttributeSet | undefined;
    readonly exitAttributes?: ((exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet) | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class OperationMetrics<Count extends Metric.Counter<number> | undefined = undefined> {
    // --- [CLASSIFICATION]

    static readonly errorType = (cause: Cause.Cause<unknown>): string => {
        const value = cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined);
        const tagged = Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag) && String.isNonEmpty(value._tag) ? Option.some(value._tag) : Option.none<string>();
        const label = Option.getOrElse(tagged, () => (Error.isError(value) && String.isNonEmpty(value.name) ? value.name : ERROR_TYPE_VALUE_OTHER));
        return Cause.hasInterruptsOnly(cause) ? 'cancelled' : label;
    };

    static readonly failureAttributes = (exit: Exit.Exit<unknown, unknown>): Metric.Metric.AttributeSet => (Exit.isSuccess(exit) ? {} : { [ATTR_ERROR_TYPE]: OperationMetrics.errorType(exit.cause) });

    // --- [CONSTRUCTORS]

    static make(options: OperationMetricsOptions & { readonly count: MetricDescriptor }): OperationMetrics<Metric.Counter<number>>;
    static make(options: OperationMetricsOptions & { readonly count?: undefined }): OperationMetrics<undefined>;
    static make(options: OperationMetricsOptions): OperationMetrics<Metric.Counter<number> | undefined>;
    static make(options: OperationMetricsOptions): OperationMetrics<Metric.Counter<number> | undefined> {
        const duration = Metric.mapInput(
            Metric.histogram(options.duration.name, {
                description: options.duration.description,
                boundaries: options.duration.boundaries,
            }),
            Duration.toSeconds,
        );
        return new OperationMetrics(duration, options.count === undefined ? undefined : Metric.counter(options.count.name, { description: options.count.description, incremental: true }), options.attributes ?? {}, options.exitAttributes ?? OperationMetrics.failureAttributes);
    }

    readonly duration: Metric.Histogram<Duration.Duration>;
    readonly count: Count;
    readonly #attributes: Metric.Metric.AttributeSet;
    readonly #exitAttributes: (exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet;

    private constructor(duration: Metric.Histogram<Duration.Duration>, count: Count, attributes: Metric.Metric.AttributeSet, exitAttributes: (exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet) {
        this.duration = duration;
        this.count = count;
        this.#attributes = attributes;
        this.#exitAttributes = exitAttributes;
    }

    // --- [OPERATIONS]

    record(elapsed: Duration.Duration, exit: Exit.Exit<unknown, unknown>, attributes?: Metric.Metric.AttributeSet): Effect.Effect<void> {
        const merged = { ...this.#attributes, ...attributes, ...this.#exitAttributes(exit) };
        const update = this.count === undefined ? Metric.update(this.duration, elapsed) : this.count.pipe(Metric.update(1), Effect.andThen(Metric.update(this.duration, elapsed)));
        return Effect.updateService(update, Metric.CurrentMetricAttributes, (current) => ({ ...current, ...merged }));
    }

    measure<A, E, R>(effect: Effect.Effect<A, E, R>, attributes?: Metric.Metric.AttributeSet): Effect.Effect<A, E, R> {
        return Clock.clockWith((clock) => {
            const started = clock.monotonicTimeNanosUnsafe();
            return Effect.onExit(effect, (exit) => this.record(Duration.nanos(clock.monotonicTimeNanosUnsafe() - started), exit, attributes));
        });
    }

    measureStream<A, E, R>(stream: Stream.Stream<A, E, R>, attributes?: Metric.Metric.AttributeSet): Stream.Stream<A, E, R> {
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
