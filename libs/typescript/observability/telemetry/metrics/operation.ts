import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER, METRIC_RPC_CLIENT_CALL_DURATION, METRIC_RPC_SERVER_CALL_DURATION } from '@opentelemetry/semantic-conventions';
import { METRIC_MCP_SERVER_OPERATION_DURATION, METRIC_MESSAGING_CLIENT_OPERATION_DURATION, METRIC_MESSAGING_PROCESS_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Array, Cause, Clock, Data, Duration, Effect, Exit, Match, Metric, Option, Predicate, Result, Stream, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface MetricDescriptor {
    readonly name: string;
    readonly description?: string | undefined;
}

interface OperationMetricsOptions {
    readonly duration: (MetricDescriptor & { readonly name: keyof typeof advisedBoundaries; readonly boundaries?: undefined }) | (MetricDescriptor & { readonly boundaries: readonly number[] });
    readonly count?: MetricDescriptor | undefined;
    readonly attributes?: Metric.Metric.AttributeSet | undefined;
    readonly exitAttributes?: ((exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const messagingDuration = [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10];
const rpcDuration = [0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60];
const advisedBoundaries = {
    [METRIC_MESSAGING_CLIENT_OPERATION_DURATION]: messagingDuration,
    [METRIC_MESSAGING_PROCESS_DURATION]: messagingDuration,
    [METRIC_RPC_CLIENT_CALL_DURATION]: rpcDuration,
    [METRIC_RPC_SERVER_CALL_DURATION]: rpcDuration,
    [METRIC_MCP_SERVER_OPERATION_DURATION]: [0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120, 300],
};

// --- [SERVICES] ------------------------------------------------------------------------

class OperationMetrics<Count extends Metric.Counter<number> | undefined = undefined> extends Data.Class<{
    readonly duration: Metric.Histogram<Duration.Duration>;
    readonly count: Count;
    readonly attributes: Metric.Metric.AttributeSet;
    readonly exitAttributes: (exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet;
}> {
    // --- [CLASSIFICATION]

    static readonly errorType = (cause: Cause.Cause<unknown>): string => {
        const value = cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined);
        return Option.liftPredicate(cause, Cause.hasInterruptsOnly).pipe(
            Option.as('cancelled'),
            Option.orElse(() => Option.liftPredicate(value, Predicate.hasProperty('_tag')).pipe(Option.map(Struct.get('_tag')), Option.filter(Predicate.isString), Option.filter(String.isNonEmpty))),
            Option.orElse(() => Option.liftPredicate(value, Error.isError).pipe(Option.map(Struct.get('name')), Option.filter(String.isNonEmpty))),
            Option.getOrElse(() => ERROR_TYPE_VALUE_OTHER),
        );
    };

    static readonly failureAttributes = (exit: Exit.Exit<unknown, unknown>): Metric.Metric.AttributeSet => Exit.match(exit, { onSuccess: () => ({}), onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: OperationMetrics.errorType(cause) }) });

    // --- [CONSTRUCTORS]

    static make(options: OperationMetricsOptions & { readonly count: MetricDescriptor }): OperationMetrics<Metric.Counter<number>>;
    static make(options: OperationMetricsOptions & { readonly count?: undefined }): OperationMetrics<undefined>;
    static make(options: OperationMetricsOptions): OperationMetrics<Metric.Counter<number> | undefined>;
    static make({ duration, count, attributes = {}, exitAttributes = OperationMetrics.failureAttributes }: OperationMetricsOptions): OperationMetrics<Metric.Counter<number> | undefined> {
        return new OperationMetrics({
            duration: Metric.mapInput(
                Metric.histogram(duration.name, {
                    description: duration.description,
                    boundaries: Match.value(duration).pipe(
                        Match.when({ boundaries: Match.defined }, ({ boundaries }) => boundaries),
                        Match.orElse(({ name }) => advisedBoundaries[name]),
                    ),
                }),
                Duration.toSeconds,
            ),
            count: Option.fromUndefinedOr(count).pipe(
                Option.map((counter) => Metric.counter(counter.name, { description: counter.description, incremental: true })),
                Option.getOrUndefined,
            ),
            attributes,
            exitAttributes,
        });
    }

    // --- [OPERATIONS]

    record(elapsed: Duration.Duration, exit: Exit.Exit<unknown, unknown>, attributes?: Metric.Metric.AttributeSet): Effect.Effect<void> {
        return Effect.all([...Array.fromNullishOr(this.count).map(Metric.update(1)), Metric.update(this.duration, elapsed)], { discard: true }).pipe(Effect.updateService(Metric.CurrentMetricAttributes, (current) => ({ ...current, ...this.attributes, ...attributes, ...this.exitAttributes(exit) })));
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
