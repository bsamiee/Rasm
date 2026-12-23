import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Context, Duration, Effect, Exit, Function, Metric, Predicate, Record, Schema, Stream, Struct, pipe } from 'effect';
import { Series } from '#/series';

// --- [TYPES] ---------------------------------------------------------------------------

const Tagged = Schema.Struct({ _tag: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tagged = Schema.is(Tagged);
const reason = Schema.is(Schema.Struct({ reason: Tagged }));

const errorType = (cause: Cause.Cause<unknown>, { unwrapReason = false, interrupted = 'canceled' } = {}) =>
    Cause.hasInterruptsOnly(cause) ? interrupted : pipe(Cause.squash(cause), (error) => (unwrapReason && reason(error) ? error.reason._tag : undefined) ?? (tagged(error) ? error._tag : undefined) ?? (Predicate.isError(error) && error.name.length > 0 ? error.name : ERROR_TYPE_VALUE_OTHER));

const boundaries = ({ min, max, precision }: { readonly min: Duration.Input; readonly max: Duration.Input; readonly precision: number }) => {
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
            counted = [],
            limits,
            onSuccess = Record.empty,
            onFailure,
        }: {
            readonly attributes?: Metric.Metric.AttributeSet;
            readonly counted?: readonly string[];
            readonly limits?: Record.ReadonlyRecord<string, number>;
            readonly onSuccess?: (value: unknown) => Metric.Metric.AttributeSet;
            readonly onFailure?: (error: unknown, cause: Cause.Cause<unknown>) => Metric.Metric.AttributeSet | undefined;
        } = {},
    ) => {
        const bounded = limits === undefined ? undefined : Function.memoize((_: Metric.MetricRegistry) => Record.map(limits, Series.limit));
        const outcome = Exit.match({ onSuccess, onFailure: (cause) => onFailure?.(Cause.squash(cause), cause) ?? { [ATTR_ERROR_TYPE]: errorType(cause) } });
        const increment = metrics.count === undefined ? Effect.void : Metric.update(metrics.count, 1);
        const record = (elapsed: Duration.Input | undefined, labels: Metric.Metric.AttributeSet = {}, exit?: Exit.Exit<unknown, unknown>) =>
            Effect.updateContext(elapsed === undefined ? increment : Effect.andThen(increment, Effect.updateService(Metric.update(metrics.duration, Duration.fromInputUnsafe(elapsed)), Metric.CurrentMetricAttributes, Struct.omit(counted))), (context: Context.Context<never>) => {
                const fields = { ...Context.get(context, Metric.CurrentMetricAttributes), ...attributes, ...labels, ...(exit && outcome(exit)) };
                return Context.add(context, Metric.CurrentMetricAttributes, bounded === undefined ? fields : Struct.evolve(fields, context.pipe(Context.get(Metric.MetricRegistry), bounded)));
            });
        const start = (labels?: Metric.Metric.AttributeSet) => Effect.map(Clock.monotonicTimeNanos, (began) => (exit: Exit.Exit<unknown, unknown>) => Effect.flatMap(Clock.monotonicTimeNanos, (end) => record(end - began, labels, exit)));
        return {
            ...metrics,
            attributes,
            record,
            measure: <A, E, R>(effect: Effect.Effect<A, E, R>, labels?: Metric.Metric.AttributeSet) => Effect.flatMap(start(labels), (finish) => Effect.onExit(effect, finish)),
            measureStream: <A, E, R>(stream: Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet) =>
                start(labels).pipe(
                    Effect.map((finish) => Stream.onExit(stream, finish)),
                    Stream.unwrap,
                ),
        };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Operation };
