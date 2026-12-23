import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, FileSystem, Ref, Schema, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Schema.optionalKey(Suite), comparisons: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey) })));
const readReport = (artifact: string) => decodeReport(readFileSync(artifact, 'utf-8'));

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;
const timing = (duration: number) => suiteOf([{ name: 'hot', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }]);
const opened = (artifact: string, suite = 'unit') => BenchGate.open({ ecosystem: 'cpp', suite, artifact, alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 1 });

// --- [TESTS] ---------------------------------------------------------------------------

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
                Effect.map(({ sha, tree, environment }) => ({
                    sha,
                    tree,
                    leaf: basename(tree),
                    cache: environment['CACHE_DIR'] === join(tree, '.cache'),
                    revision: git('-C', tree, 'rev-parse', 'HEAD').toString().trim(),
                    input: readFileSync(join(tree, 'input.txt'), 'utf-8'),
                    prepared: readFileSync(join(tree, 'prepared'), 'utf-8'),
                })),
            ),
        );

        await expect(Runtime(BenchGate.base({ root: workspace.root, ref: 'upstream', prepare: (tree) => FileSystem.FileSystem.use((fs) => fs.writeFileString(refused, tree)).pipe(Effect.andThen(Effect.fail('offline install refused'))) }))).rejects.toThrow(/offline install refused/v);

        expect({
            ...Struct.omit(prepared, ['tree']),
            retained: [prepared.tree, readFileSync(refused, 'utf-8')].map((tree) => existsSync(dirname(tree))),
            worktrees: git('worktree', 'list', '--porcelain')
                .toString()
                .match(/^worktree .+$/gmv),
        }).toStrictEqual({ sha: fork, leaf: basename(workspace.root), cache: true, revision: fork, input: 'fork', prepared: 'ready', retained: [false, false], worktrees: [`worktree ${workspace.root}`] });
    });

    it.for([
        { first: 'succeeds', head: (pair: number) => timing(730 - pair), order: ['base:0', 'head:0', 'head:1', 'base:1', 'base:2', 'head:2', 'head:3', 'base:3'], baseRounds: [[100], [101], [102], [103]], headEntry: { metrics: { wall_ns: { rounds: [[730], [729], [728], [727]] } } } },
        { first: 'fails', head: () => suiteOf([{ name: 'hot', metrics: {}, error: 'device lost' }]), order: ['base:0', 'head:0'], baseRounds: [[100]], headEntry: { error: 'device lost' } },
    ])('keeps measurements on their respective sides and alternates only when the first pair $first', ({ head, order, baseRounds, headEntry }) => {
        const observed = Effect.gen(function* () {
            const visits = yield* Ref.make<readonly string[]>([]);
            const measure = (side: string, round: (pair: number) => Suite) => (pair: number) => Ref.update(visits, Array.append(`${side}:${pair}`)).pipe(Effect.map(() => round(pair)));
            const paired = yield* BenchGate.paired({ base: measure('base', (pair) => timing(100 + pair)), head: measure('head', head), required: () => 4, baseCommit: 'abc1234' });
            return { ...paired, order: yield* Ref.get(visits) };
        });

        expect(Effect.runSync(observed)).toMatchObject({ base: { host: { commit: 'abc1234' }, benchmarks: [{ metrics: { wall_ns: { rounds: baseRounds } } }] }, head: { benchmarks: [headEntry] }, order });
    });

    it.for([
        { outcome: 'a run with no measurements', failure: { metrics: {}, error: 'device lost' }, finding: 'hot: device lost' },
        { outcome: 'a skipped run with partial metrics', failure: { skipped: true, skipReason: 'counter unavailable' }, finding: 'hot: counter unavailable' },
    ])('keeps the original failure when a later pair contains $outcome', async ({ failure, finding }, { workspace }) => {
        const artifact = join(workspace.write({ 'suite.json': 'previous report\n' }).root, 'suite.json');
        const first = timing(1000);
        const failed = new Suite({ ...first, benchmarks: first.benchmarks.map((entry) => ({ ...entry, ...failure })) });
        const compared = opened(artifact).pipe(Effect.flatMap((gate) => gate.paired({ base: () => Effect.succeed(first), head: (index) => Effect.succeed(index === 0 ? first : failed) })));

        await expect(Runtime(compared)).rejects.toMatchObject({ reason: { _tag: 'Refused', findings: [finding] } });
        expect(readFileSync(artifact, 'utf-8')).toBe('previous report\n');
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
