import type { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Cause, Effect, Function, Match, Number, Option, Predicate, Record, Result, Schema, type Scope, Struct } from 'effect';
import { Bench, classifyTimerSaturation, type FnReturnedObject, Task } from 'tinybench';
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
    readonly iteration?: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | Cause.UnknownError, R>;
}

interface Reading {
    readonly host: Host;
    readonly metrics: Metrics;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BATCH_MS = { hrtimeNow: 0.1, performanceNow: 1 };
const MAX_BATCH = 100_000;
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

const spent = (elapsed: number, batch: number, last: unknown): FnReturnedObject => ({
    overriddenDuration: batch === 1 && isOverridden(last) ? last.overriddenDuration : elapsed / batch,
    overriddenIterationCost: elapsed,
});

const hash = async (fingerprint: string): Promise<string> => new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(fingerprint))).toHex();

const MODES = {
    sync: {
        repeat(run: () => unknown, ops: number): unknown {
            for (let index = 1; index < ops; index += 1) {
                run();
            }
            return ops > 0 ? run() : undefined;
        },
        timed: (run: () => unknown, batch: number, now: Bench['now']) => (): FnReturnedObject => {
            const started = now();
            const last = MODES.sync.repeat(run, batch);
            return spent(now() - started, batch, last);
        },
    },
    async: {
        async repeat(run: () => unknown, ops: number): Promise<unknown> {
            for (let index = 1; index < ops; index += 1) {
                await run();
            }
            return ops > 0 ? await run() : undefined;
        },
        timed: (run: () => unknown, batch: number, now: Bench['now']) => async (): Promise<FnReturnedObject> => {
            const started = now();
            const last = await MODES.async.repeat(run, batch);
            return spent(now() - started, batch, last);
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
    repeat: ({ mode, run }: Subject['cycle'], ops: number): unknown => MODES[mode].repeat(run, ops),
    bare,
    empty: (mode: Subject['cycle']['mode']): Subject['cycle'] => EMPTY[mode],
    measure: <E, R>(
        group: Group,
        { smoke, batches, format, probe }: { readonly smoke: boolean; readonly batches: Record.ReadonlyRecord<string, number>; readonly format: (value: unknown) => string; readonly probe: (subject: Subject) => <A>(timing: Effect.Effect<A, Cause.UnknownError>) => Effect.Effect<readonly [A, Reading], E, R> },
    ) =>
        Effect.forEach(
            group.registrations,
            Effect.fnUntraced(function* ({ name, fn, fnOpts = {} }) {
                const key = `${group.test.fullName} > ${name}`;
                const failure = (detail: string) => (cause: unknown) => new Cause.UnknownError(cause, `Benchmark ${name} ${detail}`);
                const attempt = <A>(detail: string, operation: () => A | PromiseLike<A>) => Effect.tryPromise({ try: () => Promise.try(operation), catch: failure(detail) });
                const { beforeEach, afterEach } = fnOpts;
                const isolated = beforeEach !== undefined || afterEach !== undefined;
                const bench = new Bench({
                    ...(smoke ? PROFILES.smoke : { ...PROFILES.measured, ...group.options }),
                    ...(isolated && { time: 0, warmupTime: 0 }),
                    name,
                    signal: group.test.context.signal,
                    timestampProvider: 'auto',
                    retainSamples: true,
                    throws: true,
                    setup: (_task, mode) => (mode === 'run' ? globalThis.gc?.() : undefined),
                });
                const hooks = Struct.pick(fnOpts, ['beforeAll', 'afterAll', 'beforeEach', 'afterEach', 'signal']);
                const phase = <A, E2, R2>(task: Task, effect: Effect.Effect<A, E2, R2>) =>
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
                const iteration = <A, E2, R2>(task: Task, effect: Effect.Effect<A, E2, R2>) => attempt('beforeEach', () => beforeEach?.call(task, 'run')).pipe(Effect.andThen(effect), Effect.ensuring(Effect.orDie(attempt('afterEach', () => afterEach?.call(task, 'run')))));
                const calibrationTask = new Task(bench, name, fn, { ...hooks, async: false });
                const calibration = attempt('calibration', async () => {
                    const started = bench.now();
                    const value = fn();
                    const asynchronous = Predicate.isPromiseLike(value);
                    const resolved = asynchronous ? await value : value;
                    return { mode: fnOpts.async === true || asynchronous ? 'async' : 'sync', elapsed: bench.now() - started, cold: isOverridden(resolved) } as const;
                });
                Sink.clear();
                const { elapsed, mode, cold } = yield* phase(calibrationTask, isolated ? iteration(calibrationTask, calibration) : calibration);
                const expected = yield* attempt('calibration fingerprint', () => hash(Sink.capture(format)));
                const target = bench.timestampProvider.name === 'hrtimeNow' ? BATCH_MS.hrtimeNow : BATCH_MS.performanceNow;
                const batch = smoke || cold || isolated ? 1 : (batches[key] ?? 10 ** Math.max(0, Math.ceil(Math.log10(target / Number.max(elapsed, target / MAX_BATCH)))));
                bench.add(name, MODES[mode].timed(fn, batch, bench.now), { ...hooks, async: mode === 'async' });
                const timed = yield* Effect.fromNullishOr(bench.getTask(name)).pipe(Effect.mapError(failure('lost its task')));
                const subject: Subject = {
                    name,
                    cycle: { mode, run: fn },
                    batch,
                    cold,
                    phase: (effect) => phase(timed, effect),
                    ...(isolated && { iteration: (effect) => iteration(timed, effect) }),
                };
                const [[result, fingerprint], reading] = yield* attempt('timing', () => bench.run()).pipe(
                    Effect.flatMap(([task]) =>
                        Match.value(task?.result).pipe(
                            Match.withReturnType<Effect.Effect<BenchResult, Cause.UnknownError>>(),
                            Match.when({ state: 'completed' }, (completed) => Effect.succeed({ ...completed, name })),
                            Match.orElse((other) => Effect.fail(failure('did not complete')(other?.state))),
                        ),
                    ),
                    Effect.map((sample) => [sample, Sink.capture(format)] as const),
                    (timing) => (smoke ? bare(timing) : probe(subject)(timing)),
                );
                const measured = yield* attempt('measured fingerprint', () => hash(fingerprint));
                assert.strictEqual(measured, expected, `${name} output digest after the measured run`);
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
