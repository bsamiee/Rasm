import { Array, Effect, Function, Layer, Metric, MutableHashMap, MutableRef, Option, type Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Instruments<Name extends string> = Record.ReadonlyRecord<Name, { readonly kind: 'counter' | 'upDownCounter' | 'gauge'; readonly unit: string; readonly description?: string }>;
type Reading<Name extends string> = readonly [metric: Name, value: number | undefined, attributes?: Metric.Metric.AttributeSet];
type Series<Name extends string> = readonly [metric: Name, attributes: Metric.Metric.AttributeSet];

// --- [COMPOSITION] ---------------------------------------------------------------------

const observableMetrics = <const Name extends string, R = never>(instruments: Instruments<Name>, read: Effect.Effect<readonly Reading<NoInfer<Name>>[], never, R>): Layer.Layer<never, never, R> =>
    Layer.effectDiscard(
        Effect.gen(function* () {
            const context = yield* Effect.context<R>();
            const run = Effect.runSyncWith(context);
            const pending = MutableHashMap.empty<Series<Name>, number>();
            const series = MutableHashMap.empty<Series<Name>, Metric.Registration>();
            const hooks = { update: Function.constVoid, modify: Function.constVoid };
            const register = (key: Series<Name>, initial: number) => {
                const [name, attributes] = key;
                const { kind, unit, description } = instruments[name];
                const options = { description, attributes: { unit, ...attributes } };
                const latest = MutableRef.make(initial);
                const next = () =>
                    MutableRef.updateAndGet(latest, (previous) => {
                        const readings = MutableHashMap.has(pending, key) || !MutableHashMap.has(series, key) ? pending : sample();
                        const value = Option.getOrElse(MutableHashMap.get(readings, key), () => previous);
                        MutableHashMap.remove(readings, key);
                        return value;
                    });
                const incremental = kind === 'counter';
                return kind === 'gauge' ? Metric.registerUnsafe(Metric.gauge(name, options), context, { ...hooks, get: () => ({ value: next() }) }) : Metric.registerUnsafe(Metric.counter(name, { ...options, incremental }), context, { ...hooks, get: () => ({ count: next(), incremental }) });
            };
            const sample = () => {
                MutableHashMap.clear(pending);
                run(read).forEach(([name, value, attributes = {}]) => {
                    Array.fromNullishOr(value).forEach((reading) => {
                        MutableHashMap.set(pending, [name, attributes], reading);
                    });
                });
                Array.filter(series, ([key]) => !MutableHashMap.has(pending, key)).forEach(([key, registration]) => {
                    registration.remove();
                    MutableHashMap.remove(series, key);
                });
                Array.filter(pending, ([key]) => !MutableHashMap.has(series, key)).forEach(([key, initial]) => {
                    MutableHashMap.set(series, key, register(key, initial));
                    MutableHashMap.remove(pending, key);
                });
                return pending;
            };
            yield* Effect.acquireRelease(Effect.sync(sample), () => Effect.sync(() => MutableHashMap.forEach(series, ({ remove }) => remove())));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { observableMetrics };
