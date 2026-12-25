import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Array, Cause, Clock, Context, Data, Duration, Effect, Exit, Function, Match, Metric, Predicate, Record, Schema, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Tagged = Schema.Struct({ _tag: Schema.NonEmptyString });

class OperationMetrics<A = unknown, E = unknown> extends Data.Class<{
    readonly name: string;
    readonly description?: string | undefined;
    readonly boundaries?: readonly number[] | { readonly min: Duration.Input; readonly max: Duration.Input; readonly precision?: number | undefined } | undefined;
    readonly count?: { readonly name: string; readonly unit: string; readonly description?: string | undefined } | undefined;
    readonly attributes?: Metric.Metric.AttributeSet | undefined;
    readonly cardinalityLimits?: Record.ReadonlyRecord<string, number> | undefined;
    readonly onSuccess?: ((value: A) => Metric.Metric.AttributeSet | undefined) | undefined;
    readonly onFailure?: ((cause: Cause.Cause<E>) => Metric.Metric.AttributeSet | undefined) | undefined;
}> {
    static readonly errorType = (cause: Cause.Cause<unknown>): string => (Cause.hasInterruptsOnly(cause) ? 'canceled' : cause.pipe(Cause.squash, nameError));

    static readonly limit = (maximum: number): ((value: string) => string) => {
        const values = new Set<string>();
        return (value) => (value === ERROR_TYPE_VALUE_OTHER || (values.size >= maximum && !values.has(value)) ? ERROR_TYPE_VALUE_OTHER : Function.SK(values.add(value), value));
    };

    readonly duration = Metric.mapInput(Metric.histogram(this.name, { boundaries: Predicate.isIterable(this.boundaries) ? this.boundaries : exponentialBoundaries(this.boundaries), description: this.description, attributes: { unit: 's' } }), Duration.toSeconds);

    readonly #counts = Array.fromNullishOr(this.count).map(({ name, unit, description }) => Metric.update(Metric.counter(name, { description, incremental: true, attributes: { unit } }), 1));

    readonly #limiters = Function.memoize((_: Metric.MetricRegistry) => Record.map(this.cardinalityLimits ?? {}, (maximum) => OperationMetrics.limit(maximum)));

    record(elapsed: Duration.Input | undefined, attributes?: Metric.Metric.AttributeSet, exit?: Exit.Exit<A, E>): Effect.Effect<void> {
        const outcome = exit && Exit.match(exit, { onSuccess: (value) => this.onSuccess?.(value), onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: OperationMetrics.errorType(cause), ...this.onFailure?.(cause) }) });
        return Effect.all([...Array.fromNullishOr(elapsed).map((time) => Metric.update(this.duration, Duration.fromInputUnsafe(time))), ...this.#counts], { discard: true }).pipe(
            Effect.updateContext((context: Context.Context<never>) => Context.add(context, Metric.CurrentMetricAttributes, Struct.evolve({ ...Context.get(context, Metric.CurrentMetricAttributes), ...this.attributes, ...attributes, ...outcome }, context.pipe(Context.get(Metric.MetricRegistry), this.#limiters)))),
        );
    }

    measure<B extends A, F extends E, R>(work: Effect.Effect<B, F, R>, attributes?: Metric.Metric.AttributeSet): Effect.Effect<B, F, R>;
    measure<B, F extends E, R>(work: Stream.Stream<B, F, R>, attributes?: Metric.Metric.AttributeSet): Stream.Stream<B, F, R>;
    measure<B extends A, F extends E, R>(work: Effect.Effect<B, F, R> | Stream.Stream<B, F, R>, attributes?: Metric.Metric.AttributeSet): Effect.Effect<B, F, R> | Stream.Stream<B, F, R>;
    measure<B extends A, F extends E, R>(work: Effect.Effect<B, F, R> | Stream.Stream<B, F, R>, attributes?: Metric.Metric.AttributeSet): Effect.Effect<B, F, R> | Stream.Stream<B, F, R> {
        const start = Effect.map(Clock.monotonicTimeNanos, (began) => (exit?: Exit.Exit<A, E>) => Effect.flatMap(Clock.monotonicTimeNanos, (end) => this.record(end - began, attributes, exit)));
        return Stream.isStream(work)
            ? start.pipe(
                  Effect.map((finish) => Stream.onExit(work, Exit.match({ onSuccess: () => finish(), onFailure: (cause) => finish(Exit.failCause(cause)) }))),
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

const exponentialBoundaries = ({ min = '1 milli', max = '1 minute', precision = 0.35 }: Partial<Exclude<OperationMetrics['boundaries'], readonly number[] | undefined>> = {}) => {
    const start = Duration.toSeconds(min);
    const factor = (1 + precision) / (1 - precision);
    return Metric.exponentialBoundaries({ start, factor, count: Math.ceil((Math.log(Duration.toSeconds(max)) - Math.log(start)) / Math.log(factor)) + 2 });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OperationMetrics };
