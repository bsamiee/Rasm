import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Context, Duration, Effect, Exit, Function, Match, Metric, Record, Stream, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameError = Match.type<unknown>().pipe(
    Match.when({ reason: { _tag: Match.nonEmptyString } }, ({ reason }) => reason._tag),
    Match.when({ _tag: Match.nonEmptyString }, ({ _tag }) => _tag),
    Match.when(Match.instanceOf(Error), ({ name }) => name || ERROR_TYPE_VALUE_OTHER),
    Match.orElse(Function.constant(ERROR_TYPE_VALUE_OTHER)),
);

const errorType = (cause: Cause.Cause<unknown>) => (Cause.hasInterruptsOnly(cause) ? 'canceled' : cause.pipe(Cause.squash, nameError));

const boundaries = ({ min, max, precision = 0.35 }: { readonly min: Duration.Input; readonly max: Duration.Input; readonly precision?: number }) => {
    const start = Duration.toSeconds(min);
    const factor = (1 + precision) / (1 - precision);
    return Metric.exponentialBoundaries({ start, factor, count: Math.ceil((Math.log(Duration.toSeconds(max)) - Math.log(start)) / Math.log(factor)) + 2 });
};

const Operation = {
    errorType,
    duration: (name: string, range: readonly number[] | Parameters<typeof boundaries>[0], description?: string) => Metric.mapInput(Metric.histogram(name, { boundaries: 'min' in range ? boundaries(range) : range, description, attributes: { unit: 's' } }), Duration.toSeconds),
    make: <M extends { readonly duration: Metric.Metric<Duration.Duration, unknown>; readonly count?: Metric.Metric<number, unknown> }>(
        metrics: M,
        {
            attributes = {},
            limits = {},
            onSuccess = Record.empty,
            onFailure = Function.constUndefined,
        }: { readonly attributes?: Metric.Metric.AttributeSet; readonly limits?: Record.ReadonlyRecord<string, number>; readonly onSuccess?: (value: unknown) => Metric.Metric.AttributeSet; readonly onFailure?: (error: unknown, cause: Cause.Cause<unknown>) => Metric.Metric.AttributeSet | undefined } = {},
    ) => {
        const limiters = Function.memoize((_: Metric.MetricRegistry) =>
            Record.map(limits, (maximum) => {
                const values = new Set<string>();
                return (value: string) => (value === ERROR_TYPE_VALUE_OTHER || (values.size >= maximum && !values.has(value)) ? ERROR_TYPE_VALUE_OTHER : Function.SK(values.add(value), value));
            }),
        );
        const outcome = Exit.match({ onSuccess, onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: errorType(cause), ...onFailure(Cause.squash(cause), cause) }) });
        const record = (elapsed: Duration.Input, labels: Metric.Metric.AttributeSet = {}, exit?: Exit.Exit<unknown, unknown>) =>
            Metric.update(metrics.duration, Duration.fromInputUnsafe(elapsed)).pipe(
                Effect.andThen(metrics.count === undefined ? Effect.void : Metric.update(metrics.count, 1)),
                Effect.updateContext((context: Context.Context<never>) => Context.add(context, Metric.CurrentMetricAttributes, Struct.evolve({ ...Context.get(context, Metric.CurrentMetricAttributes), ...attributes, ...labels, ...(exit && outcome(exit)) }, context.pipe(Context.get(Metric.MetricRegistry), limiters)))),
            );
        const start = (labels?: Metric.Metric.AttributeSet) => Effect.map(Clock.monotonicTimeNanos, (began) => (exit: Exit.Exit<unknown, unknown>) => Effect.flatMap(Clock.monotonicTimeNanos, (end) => record(end - began, labels, exit)));
        function measure<A, E, R>(work: Effect.Effect<A, E, R>, labels?: Metric.Metric.AttributeSet): Effect.Effect<A, E, R>;
        function measure<A, E, R>(work: Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet): Stream.Stream<A, E, R>;
        function measure<A, E, R>(work: Effect.Effect<A, E, R> | Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet): Effect.Effect<A, E, R> | Stream.Stream<A, E, R>;
        function measure<A, E, R>(work: Effect.Effect<A, E, R> | Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet) {
            return Stream.isStream(work)
                ? start(labels).pipe(
                      Effect.map((finish) => Stream.onExit(work, finish)),
                      Stream.unwrap,
                  )
                : Effect.flatMap(start(labels), (finish) => Effect.onExit(work, finish));
        }
        return { ...metrics, attributes, record, measure };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Operation };
