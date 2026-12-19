import type { Suite } from '@rasm/benchmark/suite';
import { Function, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Bench, type BenchOptions, classifyTimerSaturation, type Fn } from 'tinybench';
import { assert, type BenchmarkProvider, type BenchResult } from 'vitest';
import { Workload } from '#/workload';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface TaskMeta {
        host?: NonNullable<Suite['host']>;
        benchmarks?: Readonly<Record<string, Pick<Suite['benchmarks'][number], 'digest' | 'metrics'>>>;
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ONCE = { time: 0, iterations: 1, warmup: false } as const;
const MEASURED = { time: 250, iterations: 25, warmupIterations: 8, warmupTime: 100 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const isColdStart = Schema.is(Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const MODES = {
    sync: {
        empty: Function.constVoid,
        rest: (run: () => unknown, ops: number, sink: { readonly output: unknown }): unknown => {
            for (let done = 1; done < ops; done += 1) {
                run();
            }
            return sink.output;
        },
    },
    async: {
        empty: () => Promise.resolve(),
        rest: async (run: () => unknown, ops: number, sink: { readonly output: unknown }): Promise<unknown> => {
            await sink.output;
            for (let done = 1; done < ops; done += 1) {
                await run();
            }
            return sink.output;
        },
    },
};

const repeat = async (work: () => unknown, ops: number) => {
    const sink: { output: unknown } = { output: undefined };
    const run = () => {
        sink.output = work();
        return sink.output;
    };
    const started = performance.now();
    const mode = Predicate.isPromiseLike(run()) ? 'async' : 'sync';
    const last = MODES[mode].rest(run, ops, sink);
    const output = mode === 'async' ? await last : last;
    return { output, mode, elapsed: performance.now() - started } as const;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const sample = async (
    { test, registrations, options }: Omit<Parameters<BenchmarkProvider['run']>[0], 'config'>,
    {
        batchMs,
        batches,
        host,
        format,
        probe,
    }: {
        readonly batchMs: number;
        readonly batches: Readonly<Record<string, number>>;
        readonly host?: NonNullable<Suite['host']>;
        readonly format: (value: unknown) => string;
        readonly probe: (workload: {
            readonly isolated: boolean;
            readonly time: () => Promise<{ readonly result: BenchResult; readonly cold: boolean }>;
            readonly read: <K extends string>(meter: (work: () => Promise<unknown>) => Promise<Readonly<Record<K, number>>>, spans: number) => Promise<Readonly<Record<K, number>>>;
        }) => Promise<{ readonly result: BenchResult; readonly metrics: Suite['benchmarks'][number]['metrics'] }>;
    },
) => {
    const encoder = new TextEncoder();
    const measured = await Array.fromAsync(registrations, async ({ name, fn, fnOpts }) => {
        const key = `${test.fullName} > ${name}`;
        const isolated = fnOpts?.beforeEach !== undefined || fnOpts?.afterEach !== undefined;
        const run = async (limits: BenchOptions, body: Fn): Promise<BenchResult> => {
            const ended = new AbortController();
            try {
                const [task] = await new Bench({ ...limits, name, signal: AbortSignal.any([test.context.signal, ended.signal]), retainSamples: true, throws: true, setup: () => globalThis.gc?.() }).add(name, body, { ...fnOpts, async: true }).run();
                return task?.result.state === 'completed' ? { ...task.result, name } : assert.fail(`ended ${task?.result.state}`);
            } finally {
                ended.abort();
            }
        };
        const observe = async (limits: BenchOptions, ops: number) => {
            const kept: { output: unknown; mode: keyof typeof MODES } = { output: undefined, mode: 'sync' };
            const result = await run(limits, async () => {
                const { output, mode, elapsed } = await repeat(fn, ops);
                Object.assign(kept, { output, mode });
                return isColdStart(output) ? output : { overriddenDuration: elapsed / ops, overriddenIterationCost: elapsed };
            });
            const digest = await crypto.subtle.digest('SHA-256', encoder.encode(format(Workload.project(fn, kept.output))));
            return { result, digest: new Uint8Array(digest).toHex(), cold: isColdStart(kept.output), empty: MODES[kept.mode].empty };
        };
        const calibrate = async (ops: number): Promise<number> => {
            const { result } = await observe({ ...ONCE, iterations: 3 }, ops);
            return result.latency.p50 * ops < batchMs ? calibrate(ops * 10) : ops;
        };
        try {
            const first = await observe(ONCE, 1);
            const batch = isolated || first.cold ? 1 : (batches[key] ?? (await calibrate(1)));
            const { result, metrics } = await probe({
                isolated,
                time: async () => {
                    const { result: timed, digest, cold } = await observe({ ...MEASURED, ...options, ...(isolated && { time: 0, warmupTime: 0 }) }, batch);
                    assert.strictEqual(digest, first.digest, 'output changed between calls, digest takes its stable part');
                    assert.isUndefined(cold ? undefined : UndefinedOr.map(timed.latency.samples, (samples) => classifyTimerSaturation(samples, timed.latency.mad)), `timer saturated over batches of ${batch}`);
                    return { result: timed, cold };
                },
                read: async (meter, spans) => {
                    const ops = isolated ? 1 : batch * spans;
                    const floor = await meter(() => repeat(first.empty, ops));
                    const { promise, resolve } = Promise.withResolvers<typeof floor>();
                    await run(ONCE, async () => resolve(await meter(() => repeat(fn, ops))));
                    return Record.map(await promise, (value, counter) => Math.max(value - floor[counter], 0) / ops);
                },
            });
            return { key, batch, result, digest: first.digest, metrics };
        } catch (error) {
            throw new Error(`${name} failed`, { cause: error });
        }
    });
    Object.assign(test.meta, { host, benchmarks: { ...test.meta.benchmarks, ...Record.fromIterableWith(measured, ({ result, digest, metrics }) => [result.name, { digest, metrics }]) } });
    return { results: measured.map(Struct.get('result')), batches: Record.fromIterableWith(measured, ({ key, batch }) => [key, batch]) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sample };
