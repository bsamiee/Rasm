import { Array, BigInt, Cause, Clock, Context, Duration, Effect, Function, Metric, MutableRef, Number, Option, Record, Schedule, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ObservableBinding<in Sample> {
    readonly register: (context: Context.Context<never>, readSample: () => Sample) => Metric.Registration;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_COALESCE_WINDOW_NANOS = 1_000_000n;
const DEFAULT_COALESCE_WINDOW = Duration.nanos(DEFAULT_COALESCE_WINDOW_NANOS);

// --- [OPERATIONS] ----------------------------------------------------------------------

const withEncoded = <Input, State>(metric: Metric.Metric<Input, State>, attributes: Metric.Metric.AttributeSet | undefined): Metric.Metric<Input, State> => (attributes === undefined || Record.isEmptyReadonlyRecord(attributes) ? metric : Metric.withAttributes(metric, attributes));

const Sampling = {
    DEFAULT_POLL_INTERVAL: Duration.seconds(5),
    fromBaselineNumber: (useBaseline: boolean, value: number, initial: number): number => (useBaseline ? Number.max(0, value - initial) : value),
    fromBaselineBigInt: (useBaseline: boolean, value: bigint, initial: bigint): bigint => (useBaseline ? BigInt.max(0n, value - initial) : value),
    bind: <Sample, Value extends number | bigint, A = Record.ReadonlyRecord<never, never>>(
        instrument:
            | { readonly kind: 'gauge'; readonly metric: Metric.Metric<never, { readonly value: Value }>; readonly encode?: ((value: A, registry: Metric.MetricRegistry) => Metric.Metric.AttributeSet) | undefined }
            | { readonly kind: 'counter' | 'upDownCounter'; readonly metric: Metric.Metric<never, { readonly count: Value; readonly incremental: boolean }>; readonly encode?: ((value: A, registry: Metric.MetricRegistry) => Metric.Metric.AttributeSet) | undefined },
        read: (sample: Sample) => NoInfer<Value>,
        ...args: {} extends A ? readonly [attributes?: NoInfer<A>] : readonly [attributes: NoInfer<A>]
    ): ObservableBinding<Sample> => ({
        register: (context, readSample) => {
            const attributes: A | undefined = args[0];
            const encoded = UndefinedOr.map(attributes, (value) => instrument.encode?.(value, Context.get(context, Metric.MetricRegistry)));
            return instrument.kind === 'gauge'
                ? Metric.registerUnsafe(withEncoded(instrument.metric, encoded), context, { get: () => ({ value: read(readSample()) }), update: Function.constVoid, modify: Function.constVoid })
                : Metric.registerUnsafe(withEncoded(instrument.metric, encoded), context, { get: () => ({ count: read(readSample()), incremental: instrument.kind === 'counter' }), update: Function.constVoid, modify: Function.constVoid });
        },
    }),
    batch: Effect.fnUntraced(function* <Sample>(options: { readonly sample: () => Sample; readonly metrics: readonly ObservableBinding<Sample>[]; readonly coalesceWindow?: Duration.Input | undefined }) {
        const context = yield* Effect.context<never>();
        const clock = yield* Clock.Clock;
        const windowNanos = Duration.fromInput(options.coalesceWindow ?? DEFAULT_COALESCE_WINDOW).pipe(Option.flatMap(Duration.toNanos), Option.getOrElse(() => DEFAULT_COALESCE_WINDOW_NANOS));
        const cached = MutableRef.make(Option.none<{ readonly sample: Sample; readonly sampledAt: bigint }>());
        const seen = new Set<number>();
        const refresh = (index: number, now: bigint): Sample => {
            const next = options.sample();
            MutableRef.set(cached, Option.some({ sample: next, sampledAt: now }));
            seen.clear();
            seen.add(index);
            return next;
        };
        yield* Effect.acquireRelease(
            Effect.sync(() =>
                options.metrics.map((binding, index) =>
                    binding.register(context, () => {
                        const now = clock.monotonicTimeNanosUnsafe();
                        return Option.match(MutableRef.get(cached), { onNone: () => refresh(index, now), onSome: ({ sample, sampledAt }) => (index === 0 || seen.has(index) || now - sampledAt > windowNanos ? refresh(index, now) : Function.SK(seen.add(index), sample)) });
                    }),
                ),
            ),
            (registrations) =>
                Effect.sync(() => {
                    registrations.forEach((registration) => {
                        registration.remove();
                    });
                    seen.clear();
                    MutableRef.set(cached, Option.none());
                }),
        );
    }),
    poll: Effect.fnUntraced(function* <Sample, Key extends string = string, E = never, R = never>(options: {
        readonly interval: Duration.Input;
        readonly sample: Effect.Effect<Sample, E, R>;
        readonly apply: (sample: Sample, previous: Option.Option<Sample>) => Effect.Effect<ReadonlySet<Key> | void>;
        readonly cleanup?: ((departed: Key) => Effect.Effect<void>) | undefined;
        readonly onError?: ((error: E) => Effect.Effect<void>) | undefined;
    }) {
        const previous = MutableRef.make(Option.none<Sample>());
        const activeKeys = MutableRef.make<ReadonlySet<Key>>(new Set());
        const tick = options.sample.pipe(
            Effect.matchEffect({
                onFailure: (error) => (options.onError === undefined ? Effect.logWarning('Collector poll failed', Cause.fail(error)) : options.onError(error)),
                onSuccess: (current) =>
                    options.apply(current, MutableRef.getAndSet(previous, Option.some(current))).pipe(
                        Effect.flatMap((nextKeys) => {
                            const { cleanup } = options;
                            return cleanup !== undefined && nextKeys !== undefined ? Effect.forEach(Array.filter(Array.fromIterable(MutableRef.getAndSet(activeKeys, nextKeys)), (key) => !nextKeys.has(key)), cleanup, { discard: true }) : Effect.void;
                        }),
                    ),
            }),
        );
        yield* Effect.addFinalizer(() => {
            const remaining = MutableRef.getAndSet(activeKeys, new Set());
            MutableRef.set(previous, Option.none());
            return options.cleanup === undefined ? Effect.void : Effect.forEach(remaining, options.cleanup, { discard: true });
        });
        yield* tick;
        yield* Effect.forkScoped(Effect.sleep(options.interval).pipe(Effect.andThen(Effect.repeat(tick, Schedule.spaced(options.interval)))));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sampling };
