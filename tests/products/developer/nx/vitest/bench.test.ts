import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join, relative } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import plugin from '@rasm/nx-vitest';
import { bench } from '@rasm/nx-vitest/executors/bench/executor';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Schema, Stream } from 'effect';
import { Csv } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';
import { version } from 'vitest/node';
import { installVitest } from '#/installed';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*","benchmarks/*"]}' };
const BENCHMARK_FILE = "import { it } from 'vitest';\n\nit('adds', ({ bench }) => bench('sum', () => 1 + 1).run({ iterations: 5, time: 1, warmupIterations: 0, warmupTime: 0 }));\n";

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('benchmark runs', () => {
    it('runs a real Vitest 5 benchmark file cleanly for a standalone project without unapproved tags', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': 'export default {};\n',
                'libs/a/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph(plugin);

        expect(graph.nodes['a']?.data.tags ?? []).toStrictEqual([]);
        expect(graph.nodes['a']?.data.targets?.['test']).toBeUndefined();
        expect(graph.nodes['a']?.data.targets?.['bench']?.configurations).toMatchObject({ update: { updateBaseline: true }, 'update-force': { updateBaseline: true, forceBaselineReset: true }, smoke: { smoke: true }, paired: { paired: true } });
        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
    });

    it('resolves baseline, ledger, and host ecosystem options from plugin options and project metadata', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'benchmarks/headless/package.json': '{"name":"headless","type":"module"}',
                'benchmarks/headless/vitest.config.ts': 'export default {};',
                'benchmarks/headless/sum.bench.ts': BENCHMARK_FILE,
                'benchmarks/host/package.json': '{"name":"host","type":"module","nx":{"metadata":{"host":"fixture"}}}',
                'benchmarks/host/vitest.config.ts': 'export default {};',
                'benchmarks/host/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph(plugin, { baselinesPath: 'benchmarks/baselines', ledgerPath: 'benchmarks/ledger/decision.tsv' });

        expect(graph.nodes['headless']?.data.tags ?? []).toStrictEqual([]);
        expect(graph.nodes['host']?.data.tags ?? []).toStrictEqual([]);
        expect(graph.nodes['headless']?.data.targets?.['bench']?.options).toMatchObject({ baselinesDir: 'benchmarks/baselines', ledgerPath: 'benchmarks/ledger/decision.tsv' });
        expect(graph.nodes['host']?.data.targets?.['bench']?.options).toMatchObject({ baselinesDir: 'benchmarks/baselines', ledgerPath: 'benchmarks/ledger/decision.tsv', ecosystem: 'fixture' });
    });

    it('selects a package and preserves its benchmark identity under the shared configuration', async ({ workspace }) => {
        const options = { outputPath: '.artifacts/vitest/{projectName}' };
        const before = await workspace
            .install(import.meta.resolve('@rasm/testing/package.json'))
            .write({
                ...ROOT,
                'benchmarks/vitest.config.ts': "import { vitestConfig } from '@rasm/testing/vitest';\n\nexport default vitestConfig.workspace(import.meta.dirname, { benchmark: '**/package.json' });\n",
                'benchmarks/a/package.json': '{"name":"a","private":true,"type":"module","devDependencies":{"vitest":"*"}}',
                'benchmarks/a/a.test.ts': "throw new Error('portable test ran in benchmark mode');\n",
                'benchmarks/a/nested/a.bench.ts': [
                    "import { BenchmarkCase } from '@rasm/testing/bench/case';",
                    "import { expect, it } from 'vitest';",
                    "it('adds', ({ bench }) => BenchmarkCase.sync(bench, 'sum', { work: () => [3, 9].reduce((total, n) => total + n, 0), validate: (sum) => expect(sum).toBe(12) }).run());",
                ].join('\n'),
                'benchmarks/b/package.json': '{"name":"b","private":true,"type":"module","devDependencies":{"vitest":"*"}}',
            })
            .graph(plugin, options);

        expect(before.nodes['b']?.data.targets?.['test']).toBeUndefined();

        const graph = await workspace.write({ 'benchmarks/b/b.browser.bench.ts': "throw new Error('sibling browser benchmark ran');\n" }).graph(plugin, options);

        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench', configuration: 'smoke' })).resolves.toMatchObject({ success: true });

        const captured = Schema.decodeSync(Schema.fromJsonString(Suite))(readFileSync(join(workspace.root, '.artifacts/vitest/a/bench/a.json'), 'utf-8'));

        expect(captured.benchmarks.map(({ name }) => name)).toStrictEqual(['nested/a.bench.ts > adds > adds > sum']);
        expect(graph.nodes['b']?.data.targets?.['bench']?.options).toMatchObject({ config: 'benchmarks/vitest.config.ts', projects: ['b browser'] });
    });

    it('fails when a benchmark throws an error', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': 'export default {};\n',
                'libs/a/broken.bench.ts': "import { it } from 'vitest';\n\nit('throws', ({ bench }) => bench('boom', () => { throw new Error('boom'); }).run({ iterations: 1, time: 1, warmupIterations: 0, warmupTime: 0 }));\n",
            })
            .graph(plugin);

        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).rejects.toSatisfy(refused(/boom/u));
    });

    it('runs a standalone benchmark located under a custom test.dir cleanly', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': "export default { test: { dir: './perf', benchmark: { include: ['*.bench.ts'] } } };\n",
                'libs/a/perf/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph(plugin);

        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
    });

    it('stores a baseline only on update and records a zero-tolerance regression without loosening the baseline', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/adobe-suite/package.json': '{"name":"adobe-suite","type":"module","nx":{"metadata":{"host":"adobe"}}}',
                'libs/adobe-suite/vitest.config.ts': 'export default {};\n',
                'libs/adobe-suite/kernel.bench.ts': [
                    "import { env } from 'node:process';",
                    "import { it } from 'vitest';",
                    "it('metered', ({ bench, task }) => {",
                    "    const alloc = Number(env['FIXTURE_ALLOC'] ?? '0');",
                    "    Object.assign(task.meta, { benchmarks: { kernel: { digest: 'ok', metrics: { leaked_handles: { samples: [alloc], budget: 'zero-tolerance' } } } } });",
                    "    return bench('kernel', () => 1 + 1).run({ iterations: 6, time: 1, warmupIterations: 0, warmupTime: 0 });",
                    '});',
                ].join('\n'),
            })
            .graph(plugin, { baselinesPath: 'baselines', outputPath: '.artifacts/vitest/{projectName}', ledgerPath: 'ledger.tsv' });
        const baselineHost = join(workspace.root, 'baselines/adobe', [platform, arch, availableParallelism()].join('-'));
        const task = { graph, project: 'adobe-suite', target: 'bench' };

        expect(graph.nodes['adobe-suite']?.data.tags ?? []).toStrictEqual([]);
        expect(graph.nodes['adobe-suite']?.data.targets?.['bench']?.options).toMatchObject({ ecosystem: 'adobe' });
        await expect(workspace.execute(bench, { ...task, configuration: 'smoke' })).resolves.toMatchObject({ success: true });
        await expect(workspace.execute(bench, task, { rounds: 1 })).rejects.toSatisfy(refused(/committed count baseline, run -c update/u));

        expect(existsSync(baselineHost)).toBe(false);
        await expect(workspace.execute(bench, { ...task, configuration: 'update' }, { rounds: 1 })).resolves.toMatchObject({ success: true });

        workspace.committed();
        const [toolchain] = Schema.decodeUnknownSync(Schema.Tuple([Schema.String]))(readdirSync(baselineHost));
        const baselineFile = join(baselineHost, toolchain, 'adobe-suite.json');
        const committed = Schema.decodeSync(Schema.fromJsonString(Suite))(readFileSync(baselineFile, 'utf-8'));

        expect(decodeURIComponent(toolchain)).toBe(['node', versions.node, 'v8', versions.v8, 'vitest', version].join('-'));
        await expect(workspace.execute(bench, task, { rounds: 1 })).resolves.toMatchObject({ success: true });

        vi.stubEnv('FIXTURE_ALLOC', '1');

        await expect(workspace.execute(bench, task, { rounds: 1 })).rejects.toSatisfy(refused(/zero-tolerance/u));

        const loosenedDisk = new Suite({
            ...committed,
            benchmarks: committed.benchmarks.map((entry) => ({
                ...entry,
                metrics: { ...entry.metrics, leaked_handles: { samples: [1], polarity: 'lower', budget: 'zero-tolerance' } },
            })),
        }).encode();
        workspace.write({ [relative(workspace.root, baselineFile)]: loosenedDisk });

        await expect(workspace.execute(bench, { ...task, configuration: 'update' }, { rounds: 1 })).rejects.toSatisfy(refused(/floor-guard rejected loosened benchmark baseline/u));

        const ledger = await Stream.make(readFileSync(join(workspace.root, 'ledger.tsv'), 'utf-8')).pipe(Stream.pipeThroughChannel(Csv.decodeString({ delimiter: '\t', headers: true })), Stream.runCollect, Effect.runPromise);

        expect(readFileSync(baselineFile, 'utf-8')).toBe(loosenedDisk);
        expect(ledger).toMatchObject([
            { mode: 'stored', ecosystem: 'adobe', suite: 'adobe-suite', metric: 'leaked_handles', baseline: '0', candidate: '0', decision: 'unchanged' },
            { mode: 'stored', ecosystem: 'adobe', suite: 'adobe-suite', metric: 'leaked_handles', baseline: '0', candidate: '1', decision: 'revert', reason: 'zero-tolerance' },
        ]);
    }, 120_000);

    it('consumes fresh raw provider Suites instead of synthesizing samples from host report summaries', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module","nx":{"metadata":{"host":"fixture"}}}',
                'libs/a/vitest.config.ts': 'export default {};',
                'libs/a/app.bench.ts': [
                    "import { mkdirSync, writeFileSync } from 'node:fs';",
                    "import { env, arch, platform } from 'node:process';",
                    "import { it } from 'vitest';",
                    "it('provider', async ({ bench }) => {",
                    "    await bench('kernel', () => 1+1).run({ retainSamples: false, iterations: 5, time: 1, warmupTime: 0, warmupIterations: 0 });",
                    "    if (env.FIXTURE_NO_ARTIFACT === '1') return;",
                    "    const dir = new URL('../../artifacts/', import.meta.url);",
                    '    mkdirSync(dir, { recursive: true });',
                    "    writeFileSync(new URL('app.json', dir), JSON.stringify({ ecosystem: 'fixture', suite: 'app', host: { platform, arch }, benchmarks: [{ name: 'kernel', digest: 'verified', metrics: { host_ms: { samples: [2, 3, 4], unit: 'ms' }, leaked: { samples: [0, 0, 0], budget: 'zero-tolerance' } } }] }));",
                    '});',
                ].join('\n'),
                'artifacts/stale.json': '{}',
            })
            .graph(plugin, { outputPath: '.artifacts/vitest/{projectName}' });
        const options = { suiteArtifactsDir: 'artifacts', rounds: 1 };

        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' }, options)).resolves.toMatchObject({ success: true });

        const artifact = join(workspace.root, '.artifacts/vitest/a/bench/a.json');

        expect(Schema.decodeSync(Schema.fromJsonString(Suite))(readFileSync(artifact, 'utf-8'))).toMatchObject({ benchmarks: [{ name: 'app > kernel', digest: 'verified', metrics: { host_ms: { samples: [2, 3, 4] }, leaked: { samples: [0, 0, 0], budget: 'zero-tolerance' } } }] });
        expect(existsSync(join(workspace.root, 'artifacts/stale.json'))).toBe(false);

        vi.stubEnv('FIXTURE_NO_ARTIFACT', '1');
        const missing = await workspace.execute(bench, { graph, project: 'a', target: 'bench' }, options).catch((error: unknown) => error);

        vi.unstubAllEnvs();

        expect(missing).toSatisfy(refused(/do not cover the measured/u));
    });
});
