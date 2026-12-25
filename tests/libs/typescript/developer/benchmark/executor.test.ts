import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Comparison } from '@rasm/benchmark/comparison';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Schema, Struct } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(Comparison.Json);

const bench = benchmarkExecutor(
    { description: 'Times one case by the duration its checkout states', options: { compared: Schema.Boolean, suites: Schema.optionalKey(Schema.NonEmptyArray(Schema.String)), folder: Schema.optionalKey(Schema.String) }, thresholds: { noiseFloorNs: 0, minDeltaRatio: 0.02 } },
    ({ compared, suites, folder }) =>
        Effect.succeed({
            ecosystem: 'fixture',
            compared,
            ...(suites !== undefined && { suites }),
            ...(folder !== undefined && { outputPath: folder }),
            prepare: ({ root }) => Effect.succeed(() => Effect.sync(() => ({ benchmarks: [{ name: 'hot', metrics: { wall_ns: { samples: [globalThis.Number(readFileSync(join(root, 'duration.txt'), 'utf-8'))] as const, unit: 'ns' } } }] }))),
        }),
);

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('timed', async ({ workspace }) => {
    const graph = await workspace.write({ '.gitignore': '.bin/\n.cache/\nreports/\n', 'package.json': '{ "name": "repo", "workspaces": ["lib"] }', 'package-lock.json': '{}', 'lib/package.json': '{ "name": "lib", "nx": { "targets": { "bench": { "executor": "nx:noop" } } } }', 'duration.txt': '1000' }).graph({});
    const task = { graph, project: 'lib', target: 'bench' };
    workspace.nested(task).committed();
    const reports = join(workspace.root, 'reports');
    return { run: (overrides: object = {}) => workspace.execute(bench, task, { compared: false, outputPath: 'reports', base: 'main', ...overrides }), reports: () => readdirSync(reports).toSorted(), report: (name: string) => decodeReport(readFileSync(join(reports, `${name}.bench.json`), 'utf-8')) };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([undefined, '', '0'])('measures where a variable that distorts a run holds %o', async (value, { timed }) => {
    vi.stubEnv('MTL_DEBUG_LAYER', value);

    await timed.run();

    expect(timed.reports()).toStrictEqual(['lib.bench.json']);
});

test('refuses to measure under a variable that distorts a run, and leaves the report before it', async ({ timed }) => {
    await timed.run();
    vi.stubEnv('MTL_DEBUG_LAYER', '1');

    await expect(timed.run({ suite: 'second' })).rejects.toSatisfy(matchError(/distort.*MTL_DEBUG_LAYER=1/v));
    expect(timed.reports()).toStrictEqual(['lib.bench.json']);
});

test('runs every suite a plugin names or the one asked for, into the folder its caller states over that of the plugin', async ({ timed }) => {
    const suites = ['timing', 'counters'];
    await timed.run({ suites });
    const every = timed.reports();
    await timed.run({ suites, suite: 'counters', folder: 'elsewhere' });

    expect([every, timed.reports()]).toStrictEqual([['counters.bench.json', 'timing.bench.json'], ['counters.bench.json']]);
    await expect(timed.run({ suites, suite: 'counter' })).rejects.toSatisfy(matchError(/missing.*suite counter.*timing.*counters/v));
});

test('removes the reports of an earlier run and no other file', async ({ workspace, timed }) => {
    workspace.write({ 'reports/kept.json': '{}' });
    await timed.run({ suite: 'first' });
    await timed.run({ suite: 'second' });

    expect(timed.reports()).toStrictEqual(['kept.json', 'second.bench.json']);
});

test('judges the workspace against its merge base by the thresholds of the plugin, which a stated option beats', async ({ workspace, timed }) => {
    workspace.write({ 'duration.txt': '1030' });

    await expect(timed.run({ compared: true })).rejects.toSatisfy(matchError(/1000\.00 -> 1030\.00 ns.*regressed/v));
    await expect(timed.run({ compared: true, minDeltaRatio: 0.05 })).resolves.toStrictEqual({ success: true });
    expect(timed.report('lib').rows.map(Struct.pick(['base', 'head', 'tolerance', 'status']))).toStrictEqual([{ base: 1000, head: 1030, tolerance: 0.05, status: 'unchanged' }]);
});
