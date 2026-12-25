import { Buffer } from 'node:buffer';
import { hash } from 'node:crypto';
import { mkdtempDisposableSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { platform } from 'node:process';
import { queryObjects } from 'node:v8';
import { Array, identity, Number, Schema } from 'effect';
import { assert, type BenchFnOptions, type BenchRunOptions, describe, expect, it, type TestContext, vi } from 'vitest';
import { nodeProvider } from '#/node-provider';
import { openInstructionCounter } from '#/open-instruction-counter';
import { Workload } from '#/workload';

// --- [VALUES] --------------------------------------------------------------------------

const COUNTERS = platform === 'linux' ? ['perf'] : [];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBatches = Schema.decodeSync(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite)));

const samplesOf = ({ task }: TestContext, name: string, metric: string) => Array.fromNullishOr(task.meta.benchmarks?.[name]?.metrics[metric]).flatMap((reading) => ('samples' in reading ? reading.samples : reading.rounds.flat()));

// --- [FIXTURES] ------------------------------------------------------------------------

const instructions = openInstructionCounter();

const measuredBy =
    ({ task }: TestContext, provider = nodeProvider(instructions)) =>
    (name: string, fnOpts: BenchFnOptions, fn: () => unknown) => ({ run: async (options: BenchRunOptions = {}) => Array.getUnsafe(await provider.run({ test: task, registrations: [{ name, fn, fnOpts }], options }), 0) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Workload, { timeout: 120_000 }, () => {
    it('charges an empty workload no allocation of its own', async (context) => {
        await Workload.measure(measuredBy(context), [[1, undefined]], (workload) => [workload('empty', { work: identity, verify: (output) => assert.isUndefined(output) })]);

        expect(samplesOf(context, 'empty 1', 'alloc_bytes').map(Math.round)).toStrictEqual([0]);
    });

    it('sizes a batch by its work where one call of it stalls', async (context) => {
        using folder = mkdtempDisposableSync(join(tmpdir(), 'batches-'));
        const file = join(folder.path, 'batches.json');
        vi.stubEnv('BENCH_BATCHES', file);
        context.onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const lock = new Int32Array(new SharedArrayBuffer(4));
        await Workload.measure(measuredBy(context), [[1, [0, 20]]], (workload) => [workload('stalled', { work: (stalls) => Atomics.wait(lock, 0, 0, Number.sumAll(stalls.splice(0, 1))), verify: (outcome) => assert.strictEqual(outcome, 'timed-out') })]);

        expect(decodeBatches(readFileSync(file, 'utf-8'))[`${context.task.fullName} > stalled 1`]).toBeGreaterThan(1);
    });

    it('charges a workload the bytes of the array it copies in each call', async (context) => {
        const doubles = Array.replicate(0.5, 1000);
        await Workload.measure(measuredBy(context), [[doubles.length, doubles]], (workload) => [workload('copy', { work: (held) => [...held], verify: (copy, held) => assert.deepStrictEqual(copy, held) })]);

        expect(samplesOf(context, `copy ${doubles.length}`, 'alloc_bytes')).toStrictEqual([expect.closeTo(doubles.length * Float64Array.BYTES_PER_ELEMENT, -3)]);
    });

    it.for(COUNTERS)('charges twice the work twice the instructions', async (_counter, context) => {
        const inputs = [1, 2].map((mebibytes) => [mebibytes, Buffer.alloc(mebibytes * 2 ** 20)] as const);
        await Workload.measure(measuredBy(context), inputs, (workload) => [workload('hash', { work: (bytes) => hash('sha256', bytes), verify: (digest) => assert.lengthOf(digest, 64) })]);

        const charged = (mebibytes: number) => {
            const samples = samplesOf(context, `hash ${mebibytes}`, 'instructions');
            return Number.sumAll(samples) / samples.length;
        };

        expect(charged(2) / charged(1)).toBeCloseTo(2, 1);
    });

    it('runs a hook with the input before each call and charges the call alone', async (context) => {
        const inputs = Array.makeBy(1_000_000, identity);
        const kept = new Set<number>();
        const refill = (held: readonly number[]) => {
            kept.clear();
            kept.add(Number.sumAll(held));
        };
        await Workload.measure(measuredBy(context), [[1, inputs]], (workload) => [workload('kept', { beforeEach: refill, work: () => kept.size, verify: (size) => assert.strictEqual(size, 1) })]);

        expect(Number.sumAll(samplesOf(context, 'kept 1', 'instructions'))).toBeLessThan(inputs.length);
        expect(samplesOf(context, 'kept 1', 'alloc_bytes')).toStrictEqual([]);
    });

    it('releases its input once measured, so later workloads run on a clean heap', async (context) => {
        class Input {
            readonly values = [1, 2, 3];
        }
        await Workload.measure(measuredBy(context), [[1, new Input()]], (workload) => [workload('held', { work: ({ values }) => values.length, verify: (length) => assert.strictEqual(length, 3) })]);

        await expect.poll(() => queryObjects(Input, { format: 'count' })).toBe(0);
    });

    it('surfaces the assertion of a failing verify under the name of its workload', async (context) => {
        const broken = Workload.measure(measuredBy(context), [[3, [1, 2, 3]]], (workload) => [workload('broken', { work: Number.sumAll, verify: (sum) => assert.strictEqual(sum, 7, 'total is wrong') })]);

        await expect(broken).rejects.toMatchObject({ message: 'broken 3 failed', cause: { message: 'total is wrong: expected 6 to equal 7' } });
    });
});
