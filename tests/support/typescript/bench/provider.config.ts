import { HeapProfiler } from '@rasm/nx/benchmark/heap';
import { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Cause, Effect, Match, Number, Record, Schema, Struct } from 'effect';
import { Bench, hrtimeNowTimestampProvider } from 'tinybench';
import type { BenchResult, BenchmarkProvider } from 'vitest';
import { BenchEnvironment } from '#/bench/environment';
import { Oracle } from '#/bench/oracle';
import { Sink } from '#/bench/sink';

// --- [MODELS] --------------------------------------------------------------------------

const Meta = Schema.Struct({
    metrics: Schema.optionalKey(Suite.fields.benchmarks.value.fields.metrics),
    digests: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: (group) =>
        Effect.gen(function* () {
            const host = BenchEnvironment.host();
            const smoke = BenchEnvironment.isSmoke();
            const profile = BenchEnvironment.profile();
            Oracle.verify('benchmark environment', host.timerOverheadNs >= 0 && host.cpuCores > 0 && host.gcExposed);
            const records = yield* Effect.forEach(
                group.registrations,
                Effect.fnUntraced(function* ({ name, fn, fnOpts }) {
                    const bench = new Bench({
                        ...profile,
                        ...(smoke ? {} : group.options),
                        signal: group.test.context.signal,
                        name,
                        timestampProvider: hrtimeNowTimestampProvider,
                        subtractTimerOverhead: true,
                        retainSamples: true,
                        throws: true,
                    });
                    bench.add(name, fn, { ...fnOpts, retainSamples: true });
                    const measured = yield* Effect.fromNullishOr(bench.getTask(name));
                    const attempt = <A>(operation: () => A | Promise<A>) => Effect.tryPromise({ try: () => Promise.resolve(operation()), catch: (cause) => new Cause.UnknownError(cause, `Benchmark ${name} failed`) });
                    const before = attempt(() => fnOpts?.beforeAll?.call(measured, 'run'));
                    const after = attempt(() => fnOpts?.afterAll?.call(measured, 'run')).pipe(Effect.orDie);
                    const iteration = attempt(() => fnOpts?.beforeEach?.call(measured, 'run')).pipe(Effect.andThen(attempt(fn)), Effect.ensuring(attempt(() => fnOpts?.afterEach?.call(measured, 'run')).pipe(Effect.orDie)));
                    const phase = Effect.gen(function* () {
                        yield* Effect.acquireRelease(
                            attempt(() => bench.setup(measured, 'run')),
                            () => attempt(() => bench.teardown(measured, 'run')).pipe(Effect.orDie),
                        );
                        yield* Effect.acquireRelease(before, () => after);
                    });
                    const run = (count: number) => Effect.forEach(Array.range(1, count), () => iteration, { discard: true });
                    Sink.clear();
                    yield* phase.pipe(Effect.andThen(run(1)), Effect.scoped);
                    const expected = Sink.capture();
                    yield* attempt(() => bench.run());
                    const result = yield* Match.value(measured.result).pipe(
                        Match.withReturnType<Effect.Effect<BenchResult, Cause.UnknownError>>(),
                        Match.when({ state: 'completed' }, (completed) => Effect.succeed({ ...completed, name })),
                        Match.orElse(({ state }) => Effect.fail(new Cause.UnknownError(state, `Benchmark ${name} did not complete`))),
                    );
                    const digest = Sink.capture();
                    Oracle.verify(name, digest === expected, `pre/post output digest ${expected} != ${digest}`);
                    const ops = smoke ? 1 : 10;
                    const metrics: Suite['benchmarks'][number]['metrics'] = yield* BenchEnvironment.measureAllocations()
                        ? HeapProfiler.measure({ before: phase, run: run(ops), after: Effect.void, clear: Effect.sync(Sink.clear) }, ops).pipe(
                              Effect.map((allocation) =>
                                  Record.map(Struct.pick(allocation, ['churnBytesPerOp', 'retainedBytesPerOp', 'externalAndArrayBufferBytes', 'retainedArrayBufferBytes']), (value): Suite['benchmarks'][number]['metrics'][string] => ({
                                      samples: [Number.max(0, value)],
                                      unit: 'bytes',
                                      polarity: 'lower',
                                      budget: 'ceiling',
                                  })),
                              ),
                          )
                        : Effect.succeed({});
                    return { result, digest, metrics };
                }),
            );
            const previous = yield* Schema.decodeUnknownEffect(Meta)(group.test.meta);
            const metrics = {
                ...previous.metrics,
                ...Record.fromEntries(records.flatMap(({ result, metrics: series }) => Record.toEntries(series).map(([metric, value]) => [`${result.name}/${metric}`, value] as const))),
            };
            const digests = {
                ...previous.digests,
                ...Record.fromIterableWith(records, ({ result, digest }) => [result.name, digest]),
            };
            Object.assign(group.test.meta, { metrics, digests, digest: Sink.digest(Record.toEntries(digests).toSorted(([left], [right]) => left.localeCompare(right))), host });
            return records.map(Struct.get('result'));
        }).pipe(Effect.runPromise),
};

export default provider;
