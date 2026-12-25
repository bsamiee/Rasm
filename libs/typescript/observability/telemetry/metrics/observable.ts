import { Array, Effect, Function, Layer, Metric, MutableHashMap, MutableRef, Option, type Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Instruments<Name extends string> = Record.ReadonlyRecord<Name, { readonly kind: 'counter' | 'upDownCounter' | 'gauge'; readonly unit: string; readonly description?: string }>;
type Reading<Name extends string> = readonly [metric: Name, value: number | undefined, attributes?: Metric.Metric.AttributeSet];

// --- [COMPOSITION] ---------------------------------------------------------------------

const observableMetrics = <const Name extends string, R = never>(instruments: Instruments<Name>, read: Effect.Effect<readonly Reading<NoInfer<Name>>[], never, R>): Layer.Layer<never, never, R> =>
    Layer.effectDiscard(
        Effect.gen(function* () {
            const context = yield* Effect.context<R>();
            const pendingReadings = MutableHashMap.empty<readonly [metric: Name, attributes: Metric.Metric.AttributeSet], number>();
            const series = MutableHashMap.empty<readonly [metric: Name, attributes: Metric.Metric.AttributeSet], Metric.Registration>();
            const sample = () => {
                MutableHashMap.clear(pendingReadings);
                Effect.runSyncWith(context)(read).forEach(([name, value, attributes = {}]) => {
                    Array.fromNullishOr(value).forEach((reading) => {
                        MutableHashMap.set(pendingReadings, [name, attributes], reading);
                    });
                });
                Array.fromIterable(series)
                    .filter(([key]) => !MutableHashMap.has(pendingReadings, key))
                    .forEach(([key, { remove }]) => {
                        remove();
                        MutableHashMap.remove(series, key);
                    });
                Array.fromIterable(pendingReadings)
                    .filter(([key]) => !MutableHashMap.has(series, key))
                    .forEach(([key, initial]) => {
                        const [name, attributes] = key;
                        const { kind, unit, description } = instruments[name];
                        const options = { description, attributes: { unit, ...attributes } };
                        const latest = MutableRef.make(initial);
                        const next = () =>
                            MutableRef.updateAndGet(latest, (lastValue) => {
                                const currentReadings = MutableHashMap.has(pendingReadings, key) || !MutableHashMap.has(series, key) ? pendingReadings : sample();
                                const value = Option.getOrElse(MutableHashMap.get(currentReadings, key), Function.constant(lastValue));
                                MutableHashMap.remove(currentReadings, key);
                                return value;
                            });
                        const noopHooks = { update: Function.constVoid, modify: Function.constVoid };
                        MutableHashMap.set(
                            series,
                            key,
                            kind === 'gauge'
                                ? Metric.registerUnsafe(Metric.gauge(name, options), context, { ...noopHooks, get: () => ({ value: next() }) })
                                : Metric.registerUnsafe(Metric.counter(name, { ...options, incremental: kind === 'counter' }), context, { ...noopHooks, get: () => ({ count: next(), incremental: kind === 'counter' }) }),
                        );
                        MutableHashMap.remove(pendingReadings, key);
                    });
                return pendingReadings;
            };
            yield* Effect.acquireRelease(Effect.sync(sample), () => Effect.sync(() => MutableHashMap.forEach(series, ({ remove }) => remove())));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { observableMetrics };
