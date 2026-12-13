import type { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Cause, Effect, Function, Match, Number, Option, Predicate, Record, Result, Schema, type Scope, Struct } from 'effect';
import { Bench, classifyTimerSaturation, type FnReturnedObject, hrtimeNow, hrtimeNowTimestampProvider } from 'tinybench';
import { assert, type BenchmarkProvider, type BenchResult } from 'vitest';
import { Sink } from '#/bench/sink';

// --- [TYPES] ---------------------------------------------------------------------------

type Group = Parameters<BenchmarkProvider['run']>[0];
type Metrics = Suite['benchmarks'][number]['metrics'];
type Host = Partial<NonNullable<Suite['host']>>;

interface Subject {
    readonly name: string;
    readonly cycle: { readonly mode: keyof typeof MODES; readonly run: () => unknown };
    readonly batch: number;
    readonly cold: boolean;
    readonly phase: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | Cause.UnknownError, Exclude<R, Scope.Scope>>;
}

interface Reading {
    readonly host: Host;
    readonly metrics: Metrics;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BATCH_MS = 0.1;
const RESOLUTION_MS = 1e-6;
const PROFILES = {
    measured: { time: 250, iterations: 25, warmup: true, warmupIterations: 8, warmupTime: 100 },
    smoke: { time: 0, iterations: 1, warmup: false, warmupIterations: 0, warmupTime: 0 },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const isOverridden = Schema.is(Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)) }));
const decodeMeta = Schema.decodeUnknownEffect(
    Schema.Struct({
        host: Schema.optionalKey(Schema.Struct({ pCoreRatio: Schema.optionalKey(Schema.Finite) })),
        benchmarks: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ digest: Schema.String, metrics: Schema.Record(Schema.String, Schema.Unknown) }))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const spent = (started: number, batch: number, last: unknown): FnReturnedObject => {
    const elapsed = hrtimeNow() - started;
    return batch === 1 && isOverridden(last) ? { overriddenDuration: last.overriddenDuration, overriddenIterationCost: elapsed } : { overriddenDuration: elapsed / batch, overriddenIterationCost: elapsed };
};

const loopSync = (run: () => unknown, ops: number): unknown => {
    const held: { last: unknown } = { last: undefined };
    for (let index = 0; index < ops; index += 1) {
        held.last = run();
    }
    return held.last;
};

const loopAsync = async (run: () => unknown, ops: number): Promise<unknown> => {
    const held: { last: unknown } = { last: undefined };
    for (let index = 0; index < ops; index += 1) {
        held.last = await run();
    }
    return held.last;
};

const MODES = {
    sync: {
        loop: loopSync,
        timed: (run: () => unknown, batch: number) => (): FnReturnedObject => {
            const started = hrtimeNow();
            return spent(started, batch, loopSync(run, batch));
        },
    },
    async: {
        loop: loopAsync,
        timed: (run: () => unknown, batch: number) => async (): Promise<FnReturnedObject> => {
            const started = hrtimeNow();
            return spent(started, batch, await loopAsync(run, batch));
        },
    },
};

const EMPTY: { readonly [M in keyof typeof MODES]: Subject['cycle'] } = {
    sync: { mode: 'sync', run: () => undefined },
    async: { mode: 'async', run: () => Promise.resolve() },
};

const bare = <A, E, R>(timing: Effect.Effect<A, E, R>): Effect.Effect<readonly [A, Reading], E, R> => Effect.map(timing, (value) => [value, { host: {}, metrics: {} }] as const);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Sampler = {
    repeat: ({ mode, run }: Subject['cycle'], ops: number): unknown => MODES[mode].loop(run, ops),
    bare,
    empty: (mode: Subject['cycle']['mode']): Subject['cycle'] => EMPTY[mode],
    measure: <E, R>(group: Group, { smoke, batches, probe }: { readonly smoke: boolean; readonly batches: Record.ReadonlyRecord<string, number>; readonly probe: (subject: Subject) => (timing: Effect.Effect<BenchResult, Cause.UnknownError>) => Effect.Effect<readonly [BenchResult, Reading], E, R> }) =>
        Effect.forEach(
            group.registrations,
            Effect.fnUntraced(function* ({ name, fn, fnOpts = {} }) {
                const key = `${group.test.fullName} > ${name}`;
                const failure = (detail: string) => (cause: unknown) => new Cause.UnknownError(cause, `Benchmark ${name} ${detail}`);
                const attempt = <A>(detail: string, operation: () => A | PromiseLike<A>) => Effect.tryPromise({ try: () => Promise.try(operation), catch: failure(detail) });
                const bench = new Bench({
                    ...(smoke ? PROFILES.smoke : { ...PROFILES.measured, ...group.options }),
                    name,
                    signal: group.test.context.signal,
                    timestampProvider: hrtimeNowTimestampProvider,
                    retainSamples: true,
                    throws: true,
                    setup: (_task, mode) => (mode === 'run' ? globalThis.gc?.() : undefined),
                });
                const hooks = Struct.pick(fnOpts, ['beforeAll', 'afterAll', 'signal']);
                const task = yield* Effect.fromNullishOr(bench.add(name, fn, hooks).getTask(name)).pipe(Effect.mapError(failure('registered no task')));
                const phase = <A, E2, R2>(effect: Effect.Effect<A, E2, R2>) =>
                    Effect.acquireRelease(
                        attempt('setup', () => bench.setup(task, 'run')),
                        () => Effect.orDie(attempt('teardown', () => bench.teardown(task, 'run'))),
                    ).pipe(
                        Effect.andThen(
                            Effect.acquireRelease(
                                attempt('beforeAll', () => fnOpts.beforeAll?.call(task, 'run')),
                                () => Effect.orDie(attempt('afterAll', () => fnOpts.afterAll?.call(task, 'run'))),
                            ),
                        ),
                        Effect.andThen(effect),
                        Effect.scoped,
                    );
                Sink.clear();
                const { beforeEach, afterEach } = fnOpts;
                const { elapsed, mode, cold } = yield* phase(
                    attempt('calibration', async () => {
                        const before = beforeEach?.call(task, 'run');
                        await before;
                        const started = hrtimeNow();
                        const value = fn();
                        const resolved = Predicate.isPromiseLike(value) ? await value : value;
                        const duration = hrtimeNow() - started;
                        const after = afterEach?.call(task, 'run');
                        await after;
                        return { mode: fnOpts.async === true || [before, value, after].some(Predicate.isPromiseLike) ? 'async' : 'sync', elapsed: duration, cold: isOverridden(resolved) } as const;
                    }),
                );
                const expected = Sink.capture();
                const batch = smoke ? 1 : (batches[key] ?? 10 ** Math.max(0, Math.ceil(Math.log10(BATCH_MS / Number.max(elapsed, RESOLUTION_MS)))));
                const finish = (value: unknown): unknown => {
                    const after = afterEach?.call(task, 'run');
                    return Predicate.isPromiseLike(after) ? Promise.resolve(after).then(() => value) : value;
                };
                const invoke = (): unknown => {
                    const value = fn();
                    return Predicate.isPromiseLike(value) ? Promise.resolve(value).then(finish) : finish(value);
                };
                const cycle = {
                    mode,
                    run:
                        beforeEach === undefined && afterEach === undefined
                            ? fn
                            : () => {
                                  const before = beforeEach?.call(task, 'run');
                                  return Predicate.isPromiseLike(before) ? Promise.resolve(before).then(invoke) : invoke();
                              },
                };
                bench.remove(name).add(name, MODES[mode].timed(cycle.run, batch), { ...hooks, async: mode === 'async' });
                const timed = yield* Effect.fromNullishOr(bench.getTask(name)).pipe(Effect.mapError(failure('lost its task')));
                const subject: Subject = { name, cycle, batch, cold, phase };
                const [result, reading] = yield* attempt('timing', () => bench.run()).pipe(
                    Effect.andThen(() =>
                        Match.value(timed.result).pipe(
                            Match.withReturnType<Effect.Effect<BenchResult, Cause.UnknownError>>(),
                            Match.when({ state: 'completed' }, (completed) => Effect.succeed({ ...completed, name })),
                            Match.orElse(({ state }) => Effect.fail(failure('did not complete')(state))),
                        ),
                    ),
                    Effect.tap(() =>
                        Effect.sync(() => {
                            assert.strictEqual(Sink.capture(), expected, `${name} output digest after the measured run`);
                        }),
                    ),
                    (timing) => (smoke ? bare(timing) : probe(subject)(timing)),
                );
                assert.strictEqual(digest, expected, `${name} output digest after the measured run`);
                const saturation = Option.fromUndefinedOr(result.latency.samples).pipe(Option.flatMapNullishOr((samples) => classifyTimerSaturation(samples, result.latency.mad)));
                yield* Option.match(saturation, { onNone: () => Effect.void, onSome: (reason) => Effect.fail(failure(`is timer-saturated (${reason}) at batch ${batch}`)(reason)) });
                return { key, batch, result, digest: expected, reading };
            }),
        ).pipe(
            Effect.map((records) => ({
                results: records.map(Struct.get('result')),
                batches: Record.fromIterableWith(records, ({ key, batch }) => [key, batch]),
                pCoreRatio: Array.filterMap(records, ({ reading }) => Result.fromNullishOr(reading.host.pCoreRatio, Function.constVoid)),
                entries: Record.fromIterableWith(records, ({ result, digest, reading }) => [result.name, { digest, metrics: reading.metrics }]),
            })),
        ),

    record: (group: Group, { pCoreRatio, entries, host }: { readonly pCoreRatio: readonly number[]; readonly entries: Record.ReadonlyRecord<string, { readonly digest: string; readonly metrics: Metrics }>; readonly host: Host }) =>
        decodeMeta(group.test.meta).pipe(
            Effect.map((held) => {
                const ratios = [...Array.fromNullishOr(held.host?.pCoreRatio), ...pCoreRatio];
                return Object.assign(group.test.meta, {
                    host: { ...host, ...Array.match(ratios, { onEmpty: () => ({}), onNonEmpty: (all) => ({ pCoreRatio: Number.ReducerMin.combineAll(all) }) }) },
                    benchmarks: { ...held.benchmarks, ...entries },
                });
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sampler };
