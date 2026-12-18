import { queryObjects } from 'node:v8';
import { nodeProvider } from '@rasm/bench/provider';
import { Workload } from '@rasm/bench/workload';
import { Array, identity, Number, Option, Record, Struct } from 'effect';
import { assert, type BenchFnOptions, type BenchRunOptions, describe, expect, it, type TestContext } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const measuredBy =
    ({ task }: TestContext) =>
    (name: string, fnOpts: BenchFnOptions, fn: () => unknown) => ({ run: async (options: BenchRunOptions = {}) => Array.getUnsafe(await nodeProvider().run({ test: task, registrations: [{ name, fn, fnOpts }], options }), 0) });

const samplesOf = ({ task }: TestContext, name: string, metric: string) =>
    Option.fromUndefinedOr(task.meta.benchmarks).pipe(
        Option.flatMap(Record.get(name)),
        Option.flatMap(({ metrics }) => Record.get(metrics, metric)),
        Option.map(Struct.get('samples')),
        Option.getOrThrow,
    );

const total = (values: readonly number[]) => Number.sumAll(values);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Workload, { timeout: 120_000 }, () => {
    it('charges an empty workload no allocation or retention of its own', async (context) => {
        await Workload.measure(measuredBy(context), [[1, undefined]], (workload) => [workload('empty', { work: identity, verify: (output) => assert.isUndefined(output) })]);

        expect([samplesOf(context, 'empty 1', 'live_bytes'), samplesOf(context, 'empty 1', 'alloc_bytes')]).toStrictEqual([[0], [0, 0]]);
    });

    it('charges a workload the array it keeps on each call', async (context) => {
        const kept: (readonly number[])[] = [];
        await Workload.measure(measuredBy(context), [[1, kept]], (workload) => [workload('kept', { work: (held) => held.push([held.length]), verify: (length) => assert.isAbove(length, 0), digest: () => 'grown' })]);

        expect(samplesOf(context, 'kept 1', 'live_bytes')[0]).toBeGreaterThanOrEqual(16);
    });

    it('releases its input once measured, so later workloads run on a clean heap', async (context) => {
        class Input {
            readonly values = [1, 2, 3];
        }
        await Workload.measure(measuredBy(context), [[1, new Input()]], (workload) => [workload('held', { work: ({ values }) => values.length, verify: (length) => assert.strictEqual(length, 3) })]);

        expect(queryObjects(Input, { format: 'count' })).toBe(0);
    });

    it('refuses a claim that one of two identical workloads is faster', async (context) => {
        const values = Array.range(1, 1000);
        const claim = (factor: number) =>
            Workload.measure(measuredBy(context), [[values.length, values]], (workload) => [workload('first', { work: total, verify: (sum) => assert.strictEqual(sum, 500_500), faster: { than: workload('second', { work: total, verify: (sum) => assert.strictEqual(sum, 500_500) }), by: () => factor } })]);

        await expect(claim(0.5)).resolves.toBeUndefined();
        await expect(claim(2)).rejects.toThrow(/^second 1000 takes .+ times first 1000 /v);
    });

    it('refuses quadratic work under a linear cost and accepts it under its own', async (context) => {
        const grown = (cost: (size: number) => number) =>
            Workload.measure(
                measuredBy(context),
                [100, 1000].map((size) => [size, Array.range(1, size)] as const),
                (workload) => [workload('pairs', { work: (values) => Number.sumAll(values.map((left) => values.reduce((sum, right) => sum + (left ^ right), 0))), verify: (sum) => assert.isAbove(sum, 0), cost })],
            );

        await expect(grown(identity)).rejects.toThrow(/^pairs 1000 takes .+ times pairs 100 /v);
        await expect(grown((size) => size ** 2)).resolves.toBeUndefined();
    });

    it('surfaces the assertion of a failing verify under the name of its workload', async (context) => {
        const broken = Workload.measure(measuredBy(context), [[3, [1, 2, 3]]], (workload) => [workload('broken', { work: total, verify: (sum) => assert.strictEqual(sum, 7, 'total is wrong') })]);

        await expect(broken).rejects.toMatchObject({ message: 'broken 3 failed', cause: { message: 'total is wrong: expected 6 to equal 7' } });
    });
});
