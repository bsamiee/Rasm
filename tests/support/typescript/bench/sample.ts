import type { Suite } from '@rasm/benchmark/suite';
import { Chunk, Function, Number, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Bench, type BenchOptions, classifyTimerSaturation } from 'tinybench';
import { assert, type BenchmarkProvider, type BenchResult } from 'vitest';
import { Workload } from '#/workload';

// --- [VALUES] --------------------------------------------------------------------------

const ONCE = { time: 0, iterations: 1, warmup: false } as const;
const TIMED = { time: 250, iterations: 3, warmupTime: 100, warmupIterations: 1 } as const;
const COUNTED = { time: 0, iterations: 9, warmupTime: 0, warmupIterations: 3 } as const;

const REPEAT = {
    sync: (run: () => unknown, ops: number, sink: { readonly output: unknown }): unknown => {
        for (let done = 1; done < ops; done += 1) {
            run();
        }
        return sink.output;
    },
    async: async (run: () => unknown, ops: number, sink: { readonly output: unknown }): Promise<unknown> => {
        await sink.output;
        for (let done = 1; done < ops; done += 1) {
            await run();
        }
        return sink.output;
    },
};

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface TaskMeta {
        host?: Partial<Suite['host']>;
        benchmarks?: Readonly<Record<string, Pick<(typeof Suite.Case)['Encoded'], 'digest' | 'metrics'>>>;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColdStart = Schema.is(Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)) }));

const repeat = async (work: () => unknown, ops: number) => {
    const sink: { output: unknown } = { output: undefined };
    const run = () => {
        sink.output = work();
        return sink.output;
    };
    const started = performance.now();
    const mode = Predicate.isPromiseLike(run()) ? 'async' : 'sync';
    const last = REPEAT[mode](run, ops, sink);
    const output = mode === 'async' ? await last : last;
    return { output, elapsed: performance.now() - started };
};

const sample = async <Cost extends string>(
    { test, registrations, options }: Omit<Parameters<BenchmarkProvider['run']>[0], 'config'>,
    {
        batchMs,
        batches,
        host,
        digest: digestOf,
        counters,
        allocated = () => 0,
        probe,
    }: {
        readonly batchMs: number;
        readonly batches: Readonly<Record<string, number>>;
        readonly host?: Partial<Suite['host']>;
        readonly digest: (value: unknown) => string | Promise<string>;
        readonly counters: () => Readonly<Record<Cost, number>> | Promise<Readonly<Record<Cost, number>>>;
        readonly allocated?: () => number;
        readonly probe: (workload: {
            readonly cold: boolean;
            readonly isolated: boolean;
            readonly measure: () => Promise<{ readonly result: BenchResult; readonly costs: readonly [Readonly<Record<Cost, number>>, ...Readonly<Record<Cost, number>>[]]; readonly allocation: number }>;
        }) => Promise<{ readonly result: BenchResult; readonly metrics: (typeof Suite.Case)['Encoded']['metrics'] }>;
    },
) => {
    const measured = await Array.fromAsync(registrations, async ({ name, fn, fnOpts }) => {
        const key = `${test.fullName} > ${name}`;
        const isolated = fnOpts?.beforeEach !== undefined || fnOpts?.afterEach !== undefined;
        const observe = async (limits: BenchOptions, ops: number, work = fn) => {
            const stop = new AbortController();
            const pass: { output: unknown; held: number; allocatedBytes: number; costs: Chunk.Chunk<Readonly<Record<Cost, number>>> } = { output: undefined, held: 0, allocatedBytes: 0, costs: Chunk.empty() };
            const bench = new Bench({
                ...limits,
                name,
                signal: AbortSignal.any([test.context.signal, stop.signal]),
                retainSamples: true,
                throws: true,
                setup: () => {
                    pass.costs = Chunk.empty();
                    globalThis.gc?.();
                    pass.held = allocated();
                },
                teardown: () => {
                    pass.allocatedBytes = allocated() - pass.held;
                },
            });
            try {
                const [task] = await bench
                    .add(
                        name,
                        async () => {
                            const before = await counters();
                            const { output, elapsed } = await repeat(work, ops);
                            const after = await counters();
                            pass.output = output;
                            pass.costs = Chunk.append(
                                pass.costs,
                                Record.map(after, (count, cost) => (count - before[cost]) / ops),
                            );
                            return isColdStart(output) ? output : { overriddenDuration: elapsed / ops, overriddenIterationCost: elapsed };
                        },
                        { ...fnOpts, async: true },
                    )
                    .run();
                return { ...pass, costs: Chunk.isNonEmpty(pass.costs) ? pass.costs : assert.fail('measured no call'), result: task?.result.state === 'completed' ? { ...task.result, name } : assert.fail(`ended ${task?.result.state}`) };
            } finally {
                stop.abort();
            }
        };
        const isLong = ({ latency }: BenchResult, ops: number): boolean => latency.p50 * ops >= batchMs * 100;
        const calibrate = async (ops: number, wasLong: boolean): Promise<number> => {
            const { result } = await observe(ONCE, ops);
            const isBatchLong = isLong(result, ops);
            return isBatchLong && wasLong ? 10 ** Math.max(0, Math.ceil(Math.log10(batchMs / result.latency.p50))) : calibrate(isBatchLong ? ops : ops * 10, isBatchLong);
        };
        try {
            const first = await observe(ONCE, 1);
            const digest = await digestOf(Workload.stableOutput(fn, first.output));
            const cold = isColdStart(first.output);
            const batch = isolated || cold ? 1 : (batches[key] ?? (await calibrate(1, isLong(first.result, 1))));
            const { result, metrics } = await probe({
                cold,
                isolated,
                measure: async () => {
                    const { output, allocatedBytes, costs, result: timed } = await observe({ ...(isolated ? COUNTED : TIMED), ...options }, batch);
                    const empty = await observe({ ...ONCE, iterations: Chunk.size(costs) }, 1, Function.constVoid);
                    const idle = Record.map(
                        await counters(),
                        (_, cost) =>
                            Chunk.getUnsafe(
                                Chunk.sortWith(empty.costs, (reading) => reading[cost], Number.Order),
                                Math.floor(Chunk.size(empty.costs) / 2),
                            )[cost],
                    );
                    assert.strictEqual(await digestOf(Workload.stableOutput(fn, output)), digest, 'output changed between calls, digest takes its stable part');
                    assert.isUndefined(cold ? undefined : UndefinedOr.map(timed.latency.samples, (samples) => classifyTimerSaturation(samples, timed.latency.mad)), `timer saturated over batches of ${batch}`);
                    return { result: timed, costs: costs.pipe(Chunk.map(Record.map((count, cost) => Math.max(0, count - idle[cost] / batch))), Chunk.toReadonlyArray), allocation: Math.max(0, allocatedBytes - empty.allocatedBytes) / (Chunk.size(costs) * batch) };
                },
            });
            return { key, batch, result, digest, metrics };
        } catch (error) {
            throw new Error(`${name} failed`, { cause: error });
        }
    });
    Object.assign(test.meta, { host, benchmarks: { ...test.meta.benchmarks, ...Record.fromIterableWith(measured, ({ result, digest, metrics }) => [result.name, { digest, metrics }]) } });
    return { results: measured.map(Struct.get('result')), batches: Record.fromIterableWith(measured, ({ key, batch }) => [key, batch]) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sample };
