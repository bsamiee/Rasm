import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, FileSystem, MutableRef, Record, Schema, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const decodeReport = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Schema.optionalKey(Suite), comparisons: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey) })));
const readReport = (artifact: string) => decodeReport(readFileSync(artifact, 'utf-8'));
const timing = (duration: number) => suiteOf([{ name: 'hot', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }]);
const opened = (artifact: string, suite = 'unit') => BenchGate.open({ ecosystem: 'cpp', suite, artifact, alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 1 });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('benchmark gate', () => {
    it('checks out the merge base of HEAD and the ref, prepares that tree, and removes it after success or a failed preparation', async ({ workspace }) => {
        const git = workspace.write({ 'input.txt': 'fork' }).committed();
        const fork = git('rev-parse', 'HEAD').toString().trim();
        git('switch', '--quiet', '--create', 'upstream');
        workspace.write({ 'input.txt': 'upstream' });
        git('commit', '--quiet', '--all', '--message', 'upstream');
        git('switch', '--quiet', 'main');
        workspace.write({ 'input.txt': 'head' });
        git('commit', '--quiet', '--all', '--message', 'head');
        const refused = join(workspace.root, 'refused-tree');

        const prepared = await Runtime(
            BenchGate.base({ root: workspace.root, ref: 'upstream', prepare: (tree) => FileSystem.FileSystem.use((fs) => fs.writeFileString(join(tree, 'prepared'), 'ready')) }).pipe(
                Effect.map(({ sha, tree }) => ({ sha, tree, input: readFileSync(join(tree, 'input.txt'), 'utf-8'), prepared: readFileSync(join(tree, 'prepared'), 'utf-8') })),
            ),
        );
        await expect(Runtime(BenchGate.base({ root: workspace.root, ref: 'upstream', prepare: (tree) => FileSystem.FileSystem.use((fs) => fs.writeFileString(refused, tree)).pipe(Effect.andThen(Effect.fail('offline install refused'))) }))).rejects.toThrow(/offline install refused/v);

        expect({ ...Struct.omit(prepared, ['tree']), retained: [prepared.tree, readFileSync(refused, 'utf-8')].map((tree) => existsSync(dirname(tree))) }).toStrictEqual({ sha: fork, input: 'fork', prepared: 'ready', retained: [false, false] });
    });

    it('measures base and head in ABBA order for every required pair and stamps the base commit on the merged base', async () => {
        const order = MutableRef.make<readonly string[]>([]);
        const roundOf = (side: 'base' | 'head') => (pair: number) =>
            Effect.sync(() => {
                MutableRef.update(order, Array.append(`${side}:${pair}`));
                return timing(100 + pair);
            });
        const paired = await Runtime(BenchGate.paired({ base: roundOf('base'), head: roundOf('head'), required: () => 4, baseCommit: 'abc1234' }));

        expect({ order: MutableRef.get(order), commit: paired.base.host?.commit, rounds: paired.base.benchmarks[0]?.metrics['wall_ns']?.rounds }).toStrictEqual({
            order: ['base:0', 'head:0', 'head:1', 'base:1', 'base:2', 'head:2', 'head:3', 'base:3'],
            commit: 'abc1234',
            rounds: [[100], [101], [102], [103]],
        });
    });

    it('measures a workload whose first pair errors once instead of for every required pair', async () => {
        const order = MutableRef.make<readonly string[]>([]);
        const roundOf = (side: 'base' | 'head', measured: Suite) => (pair: number) =>
            Effect.sync(() => {
                MutableRef.update(order, Array.append(`${side}:${pair}`));
                return measured;
            });

        await Runtime(BenchGate.paired({ base: roundOf('base', timing(100)), head: roundOf('head', suiteOf([{ name: 'hot', metrics: {}, error: 'boom' }])), required: () => 4 }));

        expect(MutableRef.get(order)).toStrictEqual(['base:0', 'head:0']);
    });

    it.for([
        { outcome: 'a run with no measurements', failure: { metrics: {}, error: 'device lost' }, finding: 'hot: device lost' },
        { outcome: 'a skipped run with partial metrics', failure: { skipped: true, skipReason: 'counter unavailable' }, finding: 'hot: counter unavailable' },
    ])('keeps the original failure when a later pair contains $outcome', async ({ failure, finding }, { workspace }) => {
        const artifact = join(workspace.root, 'suite.json');
        const first = timing(1000);
        const failed = new Suite({ ...first, benchmarks: first.benchmarks.map((entry) => ({ ...entry, ...failure })) });
        const compared = opened(artifact).pipe(Effect.flatMap((gate) => gate.paired({ base: () => Effect.succeed(first), head: (index) => Effect.succeed(index === 0 ? first : failed) })));

        await expect(Runtime(compared)).rejects.toMatchObject({ reason: { _tag: 'Refused', findings: [finding] } });
        expect(existsSync(artifact)).toBe(false);
    });

    it('compares at least the caller minimum of pairs, replaces the report with the latest comparison, and refuses a regression', async ({ workspace }) => {
        const artifact = join(workspace.root, 'reports', 'suite.json');
        const compared = (head: number) => Runtime(opened(artifact).pipe(Effect.flatMap((gate) => gate.paired({ base: () => Effect.succeed(timing(1000)), head: () => Effect.succeed(timing(head)), baseCommit: 'abc1234', minimum: 8 }))));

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
    ])('refuses a smoke run with $run and writes no report', async ({ suite, benchmarks, finding }, { workspace }) => {
        const artifact = join(workspace.root, 'suite.json');

        await expect(Runtime(opened(artifact, suite).pipe(Effect.flatMap((gate) => gate.smoke(suiteOf(benchmarks)))))).rejects.toMatchObject({ reason: { _tag: 'Refused', findings: [finding] } });

        expect(existsSync(artifact)).toBe(false);
    });

    it('writes a smoke run as the head alone, with no base or comparison', async ({ workspace }) => {
        const artifact = join(workspace.root, 'suite.json');
        const measured = timing(750);

        await Runtime(opened(artifact).pipe(Effect.flatMap((gate) => gate.smoke(measured))));
        const report = readReport(artifact);

        expect({ fields: Record.keys(report), benchmarks: report.head.benchmarks }).toStrictEqual({ fields: ['head'], benchmarks: measured.benchmarks });
    });
});
