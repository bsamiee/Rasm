import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Cause, Clock, Duration, Effect, Exit, Function, Metric, Option, Predicate, Record, Result, Schema, Stream } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const tagged = Schema.is(Schema.Struct({ _tag: Schema.NonEmptyString }));
const reason = Schema.is(Schema.Struct({ reason: Schema.Struct({ _tag: Schema.NonEmptyString }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorType = (cause: Cause.Cause<unknown>, { unwrapReason = false, interrupted = 'canceled' } = {}) => {
    const error = cause.pipe(Cause.findError, Result.orElse(Cause.findDefect), Result.getOrUndefined);
    return (Cause.hasInterruptsOnly(cause) ? interrupted : undefined) ?? (unwrapReason && reason(error) ? error.reason._tag : undefined) ?? (tagged(error) ? error._tag : undefined) ?? (Predicate.isError(error) && error.name.length > 0 ? error.name : ERROR_TYPE_VALUE_OTHER);
};

const failureAttributes = (exit: Exit.Exit<unknown, unknown>, options?: Parameters<typeof errorType>[1]): Metric.Metric.AttributeSet => Exit.match(exit, { onSuccess: Record.empty, onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: errorType(cause, options) }) });

const limit = (maximum: number) => {
    const seen = new Set<string>();
    return (value: string) => (value === ERROR_TYPE_VALUE_OTHER || (!seen.has(value) && seen.size >= maximum) ? ERROR_TYPE_VALUE_OTHER : Function.SK(seen.add(value), value));
};

const Operation = {
    errorType,
    limit,
    failureAttributes,
    relativeBoundaries: ({ min, max, precision }: { readonly min: number; readonly max: number; readonly precision: number }) => {
        const factor = (1 + precision) / (1 - precision);
        const intervals = Math.ceil((Math.log(max) - Math.log(min)) / Math.log(factor));
        return Metric.exponentialBoundaries({ start: min, factor, count: intervals + 2 });
    },
    duration: (name: string, boundaries: readonly number[], description?: string) => Metric.mapInput(Metric.histogram(name, { boundaries, description, attributes: { unit: 's' } }), Duration.toSeconds),
    make: <M extends { readonly duration: Metric.Metric<Duration.Duration, unknown>; readonly count?: Metric.Metric<number, unknown> }, Args extends readonly unknown[] = []>(
        metrics: M,
        {
            attributes = {},
            labels,
            limits,
            exitAttributes = failureAttributes,
        }: { readonly attributes?: Metric.Metric.AttributeSet; readonly labels?: (...args: Args) => Metric.Metric.AttributeSet; readonly limits?: Record.ReadonlyRecord<string, number>; readonly exitAttributes?: (exit: Exit.Exit<unknown, unknown>) => Metric.Metric.AttributeSet } = {},
    ) => {
        const budgets = Function.memoize((_: Metric.MetricRegistry) => Record.map(limits ?? {}, limit));
        const record = ({ elapsed, exit }: { readonly elapsed: Duration.Duration | undefined; readonly exit?: Exit.Exit<unknown, unknown> }, ...args: Args) =>
            Metric.MetricRegistry.use((registry) => {
                const fields = { ...attributes, ...labels?.(...args), ...(exit && exitAttributes(exit)) };
                const rules = limits === undefined ? undefined : budgets(registry);
                const bounded = rules === undefined ? fields : Record.map(fields, (value, key) => Record.get(rules, key).pipe(Option.match({ onNone: () => value, onSome: (admit) => admit(value) })));
                const annotate = Metric.withAttributes(bounded);
                const count = metrics.count === undefined ? Effect.void : metrics.count.pipe(annotate, Metric.update(1));
                return elapsed === undefined ? count : Effect.andThen(count, metrics.duration.pipe(annotate, Metric.update(elapsed)));
            });
        const start = (args: Args) =>
            Clock.Clock.useSync((clock) => {
                const began = clock.monotonicTimeNanosUnsafe();
                return (exit: Exit.Exit<unknown, unknown>) => record({ elapsed: Duration.nanos(clock.monotonicTimeNanosUnsafe() - began), exit }, ...args);
            });
        return {
            ...metrics,
            attributes,
            record,
            measure: <A, E, R>(effect: Effect.Effect<A, E, R>, ...args: Args) => Effect.flatMap(start(args), (finish) => Effect.onExit(effect, finish)),
            measureStream: <A, E, R>(stream: Stream.Stream<A, E, R>, ...args: Args) =>
                start(args).pipe(
                    Effect.map((finish) => Stream.onExit(stream, finish)),
                    Stream.unwrap,
                ),
        };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Operation };
