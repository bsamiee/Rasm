import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Context, Data, Duration, Effect, Exit, Function, Match, Metric, Predicate, Record, Schema, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Tagged = Schema.Struct({ _tag: Schema.NonEmptyString });

class OperationMetrics<Count extends Metric.Metric<number, unknown> | undefined = Metric.Metric<number, unknown> | undefined> extends Data.Class<{
    readonly name: string;
    readonly description?: string | undefined;
    readonly boundaries?: readonly number[] | { readonly min: Duration.Input; readonly max: Duration.Input; readonly precision?: number | undefined } | undefined;
    readonly count?: Count;
    readonly attributes?: Metric.Metric.AttributeSet | undefined;
    readonly cardinalityLimits?: Record.ReadonlyRecord<string, number> | undefined;
    readonly onSuccess?: ((value: unknown) => Metric.Metric.AttributeSet | undefined) | undefined;
    readonly onFailure?: ((error: unknown, cause: Cause.Cause<unknown>) => Metric.Metric.AttributeSet | undefined) | undefined;
}> {
    static readonly errorType = (cause: Cause.Cause<unknown>): string => (Cause.hasInterruptsOnly(cause) ? 'canceled' : cause.pipe(Cause.squash, nameError));

    declare readonly count: Count;

    readonly duration = Metric.mapInput(Metric.histogram(this.name, { boundaries: Predicate.isIterable(this.boundaries) ? this.boundaries : spread(this.boundaries), description: this.description, attributes: { unit: 's' } }), Duration.toSeconds);

    readonly #limiters = Function.memoize((_: Metric.MetricRegistry) =>
        Record.map(this.cardinalityLimits ?? {}, (maximum) => {
            const values = new Set<string>();
            return (value: string) => (value === ERROR_TYPE_VALUE_OTHER || (values.size >= maximum && !values.has(value)) ? ERROR_TYPE_VALUE_OTHER : Function.SK(values.add(value), value));
        }),
    );

    record(elapsed: Duration.Input, labels?: Metric.Metric.AttributeSet, exit?: Exit.Exit<unknown, unknown>): Effect.Effect<void> {
        const outcome = exit && Exit.match(exit, { onSuccess: (value) => this.onSuccess?.(value), onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: OperationMetrics.errorType(cause), ...this.onFailure?.(Cause.squash(cause), cause) }) });
        return Metric.update(this.duration, Duration.fromInputUnsafe(elapsed)).pipe(
            Effect.andThen(this.count === undefined ? Effect.void : Metric.update(this.count, 1)),
            Effect.updateContext((context: Context.Context<never>) => Context.add(context, Metric.CurrentMetricAttributes, Struct.evolve({ ...Context.get(context, Metric.CurrentMetricAttributes), ...this.attributes, ...labels, ...outcome }, context.pipe(Context.get(Metric.MetricRegistry), this.#limiters)))),
        );
    }

    measure<A, E, R>(work: Effect.Effect<A, E, R>, labels?: Metric.Metric.AttributeSet): Effect.Effect<A, E, R>;
    measure<A, E, R>(work: Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet): Stream.Stream<A, E, R>;
    measure<A, E, R>(work: Effect.Effect<A, E, R> | Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet): Effect.Effect<A, E, R> | Stream.Stream<A, E, R>;
    measure<A, E, R>(work: Effect.Effect<A, E, R> | Stream.Stream<A, E, R>, labels?: Metric.Metric.AttributeSet): Effect.Effect<A, E, R> | Stream.Stream<A, E, R> {
        const start = Effect.map(Clock.monotonicTimeNanos, (began) => (exit: Exit.Exit<unknown, unknown>) => Effect.flatMap(Clock.monotonicTimeNanos, (end) => this.record(end - began, labels, exit)));
        return Stream.isStream(work)
            ? start.pipe(
                  Effect.map((finish) => Stream.onExit(work, finish)),
                  Stream.unwrap,
              )
            : Effect.flatMap(start, (finish) => Effect.onExit(work, finish));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameError = Match.type<unknown>().pipe(
    Match.when(Schema.is(Schema.Struct({ reason: Tagged })), ({ reason }) => reason._tag),
    Match.when(Schema.is(Tagged), ({ _tag }) => _tag),
    Match.when(Match.instanceOf(Error), ({ name }) => name || ERROR_TYPE_VALUE_OTHER),
    Match.orElse(Function.constant(ERROR_TYPE_VALUE_OTHER)),
);

const spread = ({ min = '1 milli', max = '1 minute', precision = 0.35 }: Partial<Exclude<OperationMetrics['boundaries'], readonly number[] | undefined>> = {}) => {
    const start = Duration.toSeconds(min);
    const factor = (1 + precision) / (1 - precision);
    return Metric.exponentialBoundaries({ start, factor, count: Math.ceil((Math.log(Duration.toSeconds(max)) - Math.log(start)) / Math.log(factor)) + 2 });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OperationMetrics };
