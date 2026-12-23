import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Schema, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Schema.optionalKey(Suite), comparisons: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey) })));
const readReport = (artifact: string) => decodeReport(readFileSync(artifact, 'utf-8'));

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;
const timing = (duration: number) => suiteOf([{ name: 'hot', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }]);
const paired = <S>(artifact: string, measure: (side: S, label: string) => Suite, { base, head }: Readonly<Record<'base' | 'head', S>>, minimum?: number) =>
    Effect.flatMap(opened(artifact), (gate) => gate.paired({ base: { sha: 'abc1234', side: base }, head: { side: head }, minimum, measure: ({ side }, label) => Effect.sync(() => measure(side, label)) }));
const opened = (artifact: string, suite = 'unit') => BenchGate.open({ ecosystem: 'cpp', suite, artifact, alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 1 });

// --- [TESTS] ---------------------------------------------------------------------------

describe('benchmark gate', () => {
    it('alternates the build a pair runs first and keeps each round on its side', async ({ workspace }) => {
        const artifact = join(workspace.root, 'suite.json');
        const measure = vi.fn<(at: number, label: string) => Suite>((at, label) => timing(at + globalThis.Number(label.split('-')[1])));

        await Runtime(paired(artifact, measure, { base: 1000, head: 1020 }));

        const { base, head } = readReport(artifact);

        expect(measure.mock.calls.map(([, label]) => label)).toStrictEqual(['base-0', 'head-0', 'head-1', 'base-1', 'base-2', 'head-2', 'head-3', 'base-3', 'base-4', 'head-4', 'head-5', 'base-5']);
        expect([base?.host?.commit, ...[base, head].map((side) => side?.benchmarks[0]?.metrics['wall_ns']?.rounds)]).toStrictEqual(['abc1234', [[1000], [1001], [1002], [1003], [1004], [1005]], [[1020], [1021], [1022], [1023], [1024], [1025]]]);
    });

    it.for([
        { pair: 'head-0', outcome: 'a run with no measurements', failure: { metrics: {}, error: 'device lost' }, finding: 'hot: device lost', last: 'head-0' },
        { pair: 'head-1', outcome: 'a run with no measurements', failure: { metrics: {}, error: 'device lost' }, finding: 'hot: device lost', last: 'base-5' },
        { pair: 'head-1', outcome: 'a skipped run with partial metrics', failure: { skipped: true, skipReason: 'counter unavailable' }, finding: 'hot: counter unavailable', last: 'base-5' },
    ])('keeps the original failure when $pair is $outcome, ending after a first pair that failed', async ({ pair, failure, finding, last }, { workspace }) => {
        const artifact = join(workspace.write({ 'suite.json': 'previous report\n' }).root, 'suite.json');
        const first = timing(1000);
        const failed = new Suite({ ...first, benchmarks: first.benchmarks.map((entry) => ({ ...entry, ...failure })) });
        const measure = vi.fn<(side: undefined, label: string) => Suite>((_, label) => (label === pair ? failed : first));

        await expect(Runtime(paired(artifact, measure, { base: undefined, head: undefined }))).rejects.toMatchObject({ reason: { _tag: 'Refused', findings: [finding] } });
        expect(measure.mock.lastCall?.[1]).toBe(last);
        expect(readFileSync(artifact, 'utf-8')).toBe('previous report\n');
    });

    it('compares at least the caller minimum of pairs, replaces the report with the latest comparison, and refuses a regression', async ({ workspace }) => {
        const artifact = join(workspace.root, 'reports', 'suite.json');
        const compared = (head: number) => Runtime(paired(artifact, timing, { base: 1000, head }, 8));

        const unchanged = await compared(1000);

        await expect(compared(1200)).rejects.toMatchObject({ reason: { _tag: 'Refused', findings: [expect.stringMatching(/^hot \[wall_ns, median\]: 1000\.00 -> 1200\.00 ns \(20\.00%\).+\[regressed:median-regression\]$/v)] } });

        expect({ unchanged: unchanged.comparisons.map(Struct.get('status')), files: readdirSync(dirname(artifact)) }).toStrictEqual({ unchanged: ['unchanged'], files: ['suite.json'] });
        expect(readReport(artifact)).toMatchObject({
            base: { host: { commit: 'abc1234' }, benchmarks: [{ name: 'hot', metrics: { wall_ns: { rounds: Array.replicate([1000], 8) } } }] },
            head: { benchmarks: [{ name: 'hot', metrics: { wall_ns: { rounds: Array.replicate([1200], 8) } } }] },
            comparisons: [{ benchmark: 'hot', metric: 'wall_ns', statistic: 'median', n: 8, status: 'regressed', reason: 'median-regression' }],
        });
    });

    it.for([
        { run: 'an errored benchmark', suite: 'unit', benchmarks: [{ name: 'bad', metrics: {}, error: 'boom' }], finding: 'bad: boom' },
        { run: 'a skipped benchmark', suite: 'unit', benchmarks: [{ name: 'idle', metrics: {}, skipped: true }], finding: 'idle: benchmark was skipped' },
        { run: 'a benchmark with no metrics', suite: 'unit', benchmarks: [{ name: 'empty', metrics: {} }], finding: 'empty: benchmark recorded no metrics' },
        { run: 'no benchmark', suite: 'unit', benchmarks: [], finding: 'no benchmark entries' },
        { run: 'another suite', suite: 'other', benchmarks: timing(750).benchmarks, finding: 'expected cpp/other, observed cpp/unit' },
    ])('refuses to publish a run with $run and writes no report', async ({ suite, benchmarks, finding }, { workspace }) => {
        const artifact = join(workspace.root, 'suite.json');

        await expect(Runtime(opened(artifact, suite).pipe(Effect.flatMap((gate) => gate.publish(suiteOf(benchmarks)))))).rejects.toMatchObject({ reason: { _tag: 'Refused', findings: [finding] } });

        expect(existsSync(artifact)).toBe(false);
    });

    it('publishes a run as the head alone, with no base or comparison', async ({ workspace }) => {
        const artifact = join(workspace.root, 'suite.json');
        const measured = timing(750);

        await Runtime(opened(artifact).pipe(Effect.flatMap((gate) => gate.publish(measured))));
        const report = readReport(artifact);

        expect({ fields: Struct.keys(report), benchmarks: report.head.benchmarks }).toStrictEqual({ fields: ['head'], benchmarks: measured.benchmarks });
    });
});
