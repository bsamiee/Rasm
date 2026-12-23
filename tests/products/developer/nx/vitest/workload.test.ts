import { queryObjects } from 'node:v8';
import { nodeProvider } from '@rasm/bench/provider';
import { Workload } from '@rasm/bench/workload';
import { Array, identity, Number } from 'effect';
import { assert, type BenchFnOptions, type BenchRunOptions, describe, expect, it, type TestContext } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const samplesOf = ({ task }: TestContext, name: string, metric: string) => task.meta.benchmarks?.[name]?.metrics[metric]?.samples;

// --- [FIXTURES] ------------------------------------------------------------------------

const measuredBy =
    ({ task }: TestContext, provider = nodeProvider()) =>
    (name: string, fnOpts: BenchFnOptions, fn: () => unknown) => ({ run: async (options: BenchRunOptions = {}) => Array.getUnsafe(await provider.run({ test: task, registrations: [{ name, fn, fnOpts }], options }), 0) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Workload, { timeout: 120_000 }, () => {
    it('charges an empty workload no allocation or retention of its own', async (context) => {
        await Workload.measure(measuredBy(context), [[1, undefined]], (workload) => [workload('empty', { work: identity, verify: (output) => assert.isUndefined(output) })]);

        expect([samplesOf(context, 'empty 1', 'live_bytes'), samplesOf(context, 'empty 1', 'alloc_bytes')]).toStrictEqual([[0], [0, 0]]);
    });

    it('charges the array kept by each workload and treats setup as a boundary between calls', async (context) => {
        const kept = new Set<readonly number[]>();
        const provider = nodeProvider(async ({ read, time }) => {
            const { calls } = await read(async (run) => {
                const before = kept.size;
                await run();
                return { calls: (kept.size - before) ** 2 };
            }, 2);
            return { ...(await time()), metrics: { isolated_calls: { samples: [calls], unit: 'count', polarity: 'lower', budget: 'zero-tolerance' } } };
        });
        await Workload.measure(measuredBy(context, provider), [[1, kept]], (workload) => [workload('kept', { beforeEach: () => kept.clear(), work: (held) => held.add([held.size]).size, verify: (size) => assert.strictEqual(size, 1) })]);

        expect(samplesOf(context, 'kept 1', 'isolated_calls')).toStrictEqual([1]);
        expect(samplesOf(context, 'kept 1', 'live_bytes')?.[0]).toBeGreaterThanOrEqual(16);
    });

    it('releases its input once measured, so later workloads run on a clean heap', async (context) => {
        class Input {
            readonly values = [1, 2, 3];
        }
        await Workload.measure(measuredBy(context), [[1, new Input()]], (workload) => [workload('held', { work: ({ values }) => values.length, verify: (length) => assert.strictEqual(length, 3) })]);

        expect(queryObjects(Input, { format: 'count' })).toBe(0);
    });

    it('surfaces the assertion of a failing verify under the name of its workload', async (context) => {
        const broken = Workload.measure(measuredBy(context), [[3, [1, 2, 3]]], (workload) => [workload('broken', { work: Number.sumAll, verify: (sum) => assert.strictEqual(sum, 7, 'total is wrong') })]);

        await expect(broken).rejects.toMatchObject({ message: 'broken 3 failed', cause: { message: 'total is wrong: expected 6 to equal 7' } });
    });
});
