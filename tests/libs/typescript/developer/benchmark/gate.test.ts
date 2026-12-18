import { existsSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { dirname, join } from 'node:path';
import { execPath } from 'node:process';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, MutableRef, Option, Stream, Struct } from 'effect';
import { Csv } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const counts = (instructions: number) => [{ name: 'hot', metrics: { instructions: { samples: [instructions], budget: 'instructions', sampling: 'exact' }, alloc_bytes: { samples: [64], unit: 'bytes', sampling: 'exact' } } }] as const;
const timing = (duration: number) => suiteOf([{ name: 'hot', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('benchmark gate', () => {
    it('names the command recording a baseline when none exists, stores only counts, and logs each comparison before refusing a regression', async ({ workspace }) => {
        vi.stubEnv('NX_TASK_TARGET_PROJECT', '@rasm/bench-unit');
        vi.stubEnv('NX_TASK_TARGET_TARGET', 'bench');
        vi.stubEnv('NX_TASK_TARGET_CONFIGURATION', 'counters');
        const measured = (instructions: number, duration: number) => suiteOf([...counts(instructions), { name: 'timer', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }]);
        const check = (candidate: Suite, updateBaseline = false) => Runtime(BenchGate.open({ root: workspace.root, project: 'benchmarks/unit', ecosystem: 'cpp', suite: 'unit', artifact: join(workspace.root, 'suite.json'), updateBaseline }).pipe(Effect.flatMap((gate) => gate.check(candidate))));
        const path = Suite.resolvePath({ directory: join(workspace.root, 'benchmarks/baselines'), ecosystem: 'cpp', suite: 'unit', cpuCores: availableParallelism() });

        await expect(check(measured(1000, 750))).rejects.toThrow(/committed count baseline, recorded by `nx run @rasm\/bench-unit:bench:counters --updateBaseline`/v);

        await check(measured(1000, 750), true);
        await check(measured(800, 100_000));

        await expect(check(measured(1300, 100))).rejects.toThrow(/regressed:median-regression/v);

        const ledger = readFileSync(join(workspace.root, 'benchmarks/ledger/decision.tsv'), 'utf-8');
        const decisions = await Runtime(Stream.make(ledger).pipe(Stream.pipeThroughChannel(Csv.decodeString({ delimiter: '\t', headers: true })), Stream.runCollect));
        const artifact = await Runtime(Suite.read(join(workspace.root, 'suite.json')));

        expect(decisions.map(({ mode, metric, decision }) => [mode, metric, decision])).toStrictEqual([
            ['stored', 'instructions', 'keep'],
            ['stored', 'alloc_bytes', 'unchanged'],
            ['stored', 'instructions', 'revert'],
            ['stored', 'alloc_bytes', 'unchanged'],
        ]);
        await expect(Runtime(Suite.read(path)).then(Option.map(Struct.get('benchmarks')))).resolves.toStrictEqual(Option.some(suiteOf(counts(1000)).benchmarks));
        expect(Option.map(artifact, Struct.get('benchmarks'))).toStrictEqual(Option.some(measured(1300, 100).benchmarks));
    });

    it('isolates merge-base checkouts and removes them after success or a failed install', async ({ workspace }) => {
        workspace.write({ 'package.txt': 'committed input' }).committed();
        const options = { root: workspace.root, ref: 'HEAD' };
        const install = [execPath, '-e', 'require("node:fs").writeFileSync("prepared", "ready")'] as const;
        const failedInstall = join(workspace.root, 'failed-install');

        await expect(Runtime(BenchGate.base({ ...options, install: [execPath, '-e', 'require("node:fs").writeFileSync(process.argv[1], process.cwd()); process.exit(1)', failedInstall] }))).rejects.toThrow(/exited 1/v);

        const { plain, prepared, read } = await Runtime(
            Effect.all({ plain: BenchGate.base(options), prepared: BenchGate.base({ ...options, install }) }).pipe(
                Effect.map((bases) => ({ ...bases, read: { committed: readFileSync(join(bases.prepared.tree, 'package.txt'), 'utf-8'), prepared: readFileSync(join(bases.prepared.tree, 'prepared'), 'utf-8'), plain: existsSync(join(bases.plain.tree, 'prepared')) } })),
            ),
        );

        expect({ sha: prepared.sha, ...read }).toStrictEqual({ sha: plain.sha, committed: 'committed input', prepared: 'ready', plain: false });
        expect([plain.tree, prepared.tree, readFileSync(failedInstall, 'utf-8')].map((tree) => existsSync(dirname(tree)))).toStrictEqual([false, false, false]);
    });

    it.for([
        { run: 'a partial run', options: { words: ['--filter=hot'] }, pattern: /not a partial one/v },
        { run: 'an update from a diagnostic run', options: { diagnostic: true, updateBaseline: true }, pattern: /diagnostic benchmark run/v },
        { run: 'an update outside a benchmarks folder', options: { project: 'unit', updateBaseline: true }, pattern: /benchmarks folder holding the project/v },
    ])('refuses $run before measuring', async ({ options, pattern }, { workspace }) => {
        await expect(Runtime(BenchGate.open({ root: workspace.root, project: 'benchmarks/unit', ecosystem: 'cpp', suite: 'unit', alpha: 0.05, ...options }))).rejects.toThrow(pattern);
    });

    it.for([
        { run: 'an errored benchmark', benchmarks: [{ name: 'bad', metrics: {}, error: 'boom' }], pattern: /bad: boom/v },
        { run: 'a skipped benchmark', benchmarks: [{ name: 'idle', metrics: {}, skipped: true }], pattern: /idle: benchmark was skipped/v },
        { run: 'no benchmark', benchmarks: [], pattern: /benchmark entries/v },
    ])('refuses a run with $run and records no baseline, a forced reset included', async ({ benchmarks, pattern }, { workspace }) => {
        const opened = BenchGate.open({ root: workspace.root, project: 'benchmarks/unit', ecosystem: 'cpp', suite: 'unit', updateBaseline: true, forceBaselineReset: true, alpha: 0.05 }).pipe(Effect.flatMap(({ check }) => check(suiteOf(benchmarks))));

        await expect(Runtime(opened)).rejects.toThrow(pattern);

        expect(existsSync(join(workspace.root, 'benchmarks/baselines'))).toBe(false);
    });

    it('alternates base and head in ABBA order in BenchGate.paired and evaluates paired rounds through gate.paired', async ({ workspace }) => {
        const order = MutableRef.make<readonly string[]>([]);
        const roundOf = (side: 'base' | 'head', value: number) => (pair: number) =>
            Effect.sync(() => {
                MutableRef.update(order, Array.append(`${side}:${pair}`));
                return timing(value + pair);
            });
        const paired = await Runtime(BenchGate.paired({ base: roundOf('base', 100), head: roundOf('head', 100), required: () => 4, baseCommit: 'abc1234' }));

        expect(MutableRef.get(order)).toStrictEqual(['base:0', 'head:0', 'head:1', 'base:1', 'base:2', 'head:2', 'head:3', 'base:3']);
        expect(paired.base.host?.commit).toBe('abc1234');
        expect(paired.base.benchmarks[0]?.metrics['wall_ns']?.rounds).toStrictEqual([[100], [101], [102], [103]]);

        const runPaired = (headValue: number) =>
            Runtime(
                BenchGate.open({ root: workspace.root, project: 'unit', ecosystem: 'cpp', suite: 'unit', alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 1 }).pipe(Effect.flatMap((gate) => gate.paired({ base: () => Effect.succeed(timing(1000)), head: () => Effect.succeed(timing(headValue)), baseCommit: 'abc1234' }))),
            );

        await expect(runPaired(1000)).resolves.toBeUndefined();
        await expect(runPaired(1200)).rejects.toThrow(/regressed:median-regression/v);
    });
});
