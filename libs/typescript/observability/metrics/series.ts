import { ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import { Effect, Function, Iterable, Layer, Metric, MutableRef, type Schedule, type Scope, UndefinedOr } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Series = {
    limit: (maximum: number) => {
        const values = new Set<string>();
        return (value: string) => (value === ERROR_TYPE_VALUE_OTHER || (values.size >= maximum && !values.has(value)) ? ERROR_TYPE_VALUE_OTHER : Function.SK(values.add(value), value));
    },
    observe: Effect.fnUntraced(function* <K, A>(sample: () => ReadonlyMap<K, A>, bind: (key: K, register: <I, S>(metric: Metric.Metric<I, S>, project: (value: A) => S) => Metric.Registration) => readonly Metric.Registration[]) {
        const context = yield* Effect.context<never>();
        const open = (key: K, value: A) => {
            const current = MutableRef.make(value);
            const registrations = bind(key, (metric, project) => Metric.registerUnsafe(metric, context, { get: () => project(MutableRef.get(current)), update: Function.constVoid, modify: Function.constVoid }));
            return { current, close: () => registrations.forEach(({ remove }) => remove()) };
        };
        const active = new Map<K, ReturnType<typeof open>>();
        yield* Effect.addFinalizer(() => Effect.sync(() => active.forEach(({ close }) => close())));
        return () => {
            const rows = sample();
            Iterable.forEach(
                Iterable.filter(active, ([key]) => !rows.has(key)),
                ([key, row]) => {
                    row.close();
                    active.delete(key);
                },
            );
            rows.forEach((value, key) => {
                UndefinedOr.match(active.get(key), { onUndefined: () => active.set(key, open(key, value)), onDefined: (row) => MutableRef.set(row.current, value) });
            });
        };
    }),
    layer: <R, E>(schedule: Schedule.Schedule<unknown>, ...sources: readonly Effect.Effect<() => void, E, R | Scope.Scope>[]) =>
        Effect.all(sources).pipe(
            Effect.flatMap((samples) => Effect.sync(() => samples.forEach((sample) => sample())).pipe(Effect.repeat(schedule), Effect.forkScoped({ startImmediately: true }))),
            Layer.effectDiscard,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Series };
