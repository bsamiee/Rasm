import { existsSync, readFileSync } from 'node:fs';
import { join, relative } from 'node:path';
import { arch, platform } from 'node:process';
import plugin from '@rasm/nx-vitest';
import { bench } from '@rasm/nx-vitest/executors/bench/executor';
import { Suite } from '@rasm/nx/benchmark/suite';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { installVitest } from '#/installed';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const BENCHMARK_FILE = "import { it } from 'vitest';\n\nit('adds', ({ bench }) => bench('sum', () => 1 + 1).run({ iterations: 5, time: 1, warmupIterations: 0, warmupTime: 0 }));\n";

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('benchmark runs', () => {
    it('runs a real Vitest 5 benchmark file cleanly for a standalone project and tags bench:headless', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': 'export default {};\n',
                'libs/a/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph(plugin);

        expect(graph.nodes['a']?.data.tags).toContain('bench:headless');
        expect(graph.nodes['a']?.data.targets?.['test']).toBeUndefined();
        expect(graph.nodes['a']?.data.targets?.['bench']?.configurations).toMatchObject({ update: { updateBaseline: true }, smoke: { smoke: true } });
        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
    });

    it('infers durable baseline and ledger paths from explicitly tagged benchmark suites', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/headless/package.json': '{"name":"headless","type":"module","nx":{"tags":["bench:headless"]}}',
                'libs/headless/vitest.config.ts': 'export default {};',
                'libs/headless/sum.bench.ts': BENCHMARK_FILE,
                'libs/host/package.json': '{"name":"host","type":"module","nx":{"tags":["bench:host"],"metadata":{"host":"fixture"}}}',
                'libs/host/vitest.config.ts': 'export default {};',
                'libs/host/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph(plugin);

        expect(graph.nodes['headless']?.data.targets?.['bench']?.options).toMatchObject({ baselinesDir: 'libs/baselines', ledgerPath: 'libs/ledger/decision.tsv' });
        expect(graph.nodes['host']?.data.targets?.['bench']?.options).toMatchObject({ baselinesDir: 'libs/baselines', ledgerPath: 'libs/ledger/decision.tsv', suiteArtifactsDir: '.artifacts/bench/fixture', ecosystem: 'fixture' });
    });

    it('runs only the named project benchmark files without executing regular tests or sibling benchmarks', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: ['packages/*'] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/a/a.test.ts': "import { writeFileSync } from 'node:fs';\nimport { test } from 'vitest';\n\ntest('test ran', () => writeFileSync('a-test-ran', ''));\n",
                'packages/a/a.bench.ts': "import { writeFileSync } from 'node:fs';\nimport { it } from 'vitest';\n\nit('bench ran', ({ bench }) => bench('mark', () => writeFileSync('a-bench-ran', '')).run({ iterations: 1, time: 1, warmupIterations: 0, warmupTime: 0 }));\n",
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/b.bench.ts': "import { writeFileSync } from 'node:fs';\nimport { it } from 'vitest';\n\nit('sibling ran', ({ bench }) => bench('mark', () => writeFileSync('b-bench-ran', '')).run({ iterations: 1, time: 1, warmupIterations: 0, warmupTime: 0 }));\n",
            })
            .graph(plugin);

        const result = await workspace.execute(bench, { graph, project: 'a', target: 'bench' });

        expect(result).toMatchObject({ success: true });
        expect([existsSync(join(workspace.root, 'a-bench-ran')), existsSync(join(workspace.root, 'a-test-ran')), existsSync(join(workspace.root, 'b-bench-ran'))]).toStrictEqual([true, false, false]);
    });

    it('runs benchmark mode when invoked via @rasm/nx-vitest:bench even if benchmark option is omitted', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module","nx":{"targets":{"bench":{"executor":"@rasm/nx-vitest:bench","options":{"config":"libs/a/vitest.config.ts","projects":[""]}}}}}',
                'libs/a/vitest.config.ts': 'export default {};\n',
                'libs/a/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph({});

        await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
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

    it('gates baselines under ecosystem/platform-arch via @rasm/nx/benchmark, enforces git ratchet, supports smoke, and tags bench:host when metadata.host is set', async ({ workspace }) => {
        const meteredBench = [
            "import { env } from 'node:process';",
            "import { it } from 'vitest';",
            "it('metered', ({ bench, task }) => {",
            "    const churn = Number(env['FIXTURE_CHURN'] ?? '0');",
            "    const alloc = Number(env['FIXTURE_ALLOC'] ?? '0');",
            "    Object.assign(task.meta, { digest: 'ok', metrics: { 'kernel/churn_bytes': { samples: [churn, churn, churn, churn, churn, churn], unit: 'bytes', budget: 'ceiling' }, 'kernel/leaked_handles': { samples: [alloc, alloc, alloc, alloc, alloc, alloc], budget: 'zero-tolerance' } } });",
            "    return bench('kernel', () => 1 + 1).run({ iterations: 6, time: 1, warmupIterations: 0, warmupTime: 0 });",
            '});',
        ].join('\n');
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/adobe-suite/package.json': '{"name":"adobe-suite","type":"module","nx":{"metadata":{"host":"adobe"}}}',
                'libs/adobe-suite/vitest.config.ts': 'export default {};\n',
                'libs/adobe-suite/kernel.bench.ts': `${meteredBench}\n`,
            })
            .graph(plugin, { baselinesPath: 'baselines', outputPath: '.artifacts/vitest/{projectName}', ledgerPath: 'ledger.tsv' });
        const baselineFile = Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'adobe', suite: 'adobe-suite', platform, arch });

        expect(graph.nodes['adobe-suite']?.data.tags).toContain('bench:host');
        expect(graph.nodes['adobe-suite']?.data.targets?.['bench']?.options).toMatchObject({ ecosystem: 'adobe', baselinesDir: 'baselines', ledgerPath: 'ledger.tsv' });

        const smoke = await workspace.execute(bench, { graph, project: 'adobe-suite', target: 'bench', configuration: 'smoke' });

        await expect(workspace.execute(bench, { graph, project: 'adobe-suite', target: 'bench' }, { rounds: 1 })).rejects.toSatisfy(refused(/missing/u));

        const created = await workspace.execute(bench, { graph, project: 'adobe-suite', target: 'bench', configuration: 'update' }, { rounds: 1 });
        workspace.committed();
        const recorded = readFileSync(baselineFile, 'utf-8');

        const steady = await workspace.execute(bench, { graph, project: 'adobe-suite', target: 'bench' }, { noiseFloorNs: 1e9, minDeltaRatio: 100, tailRatio: 100, rounds: 1 });

        vi.stubEnv('FIXTURE_ALLOC', '1');
        const zeroAllocViolation = await workspace.execute(bench, { graph, project: 'adobe-suite', target: 'bench' }, { noiseFloorNs: 1e9, minDeltaRatio: 100, tailRatio: 100, rounds: 1 }).catch((error: unknown) => error);
        const committed = Schema.decodeSync(Schema.fromJsonString(Suite))(recorded);
        const loosenedDisk = new Suite({
            ...committed,
            benchmarks: committed.benchmarks.map((entry) => ({
                ...entry,
                metrics: { ...entry.metrics, leaked_handles: { samples: [1, 1, 1, 1, 1, 1], polarity: 'lower', budget: 'zero-tolerance' } },
            })),
        }).encode();
        workspace.write({ [relative(workspace.root, baselineFile)]: loosenedDisk });
        const loosenedUpdate = await workspace.execute(bench, { graph, project: 'adobe-suite', target: 'bench', configuration: 'update' }, { noiseFloorNs: 1e9, minDeltaRatio: 100, tailRatio: 100, rounds: 1 }).catch((error: unknown) => error);

        vi.unstubAllEnvs();

        const ledger = readFileSync(join(workspace.root, 'ledger.tsv'), 'utf-8');

        expect({
            smoke: smoke.success,
            created: created.success,
            baselineExists: existsSync(baselineFile),
            outputExists: existsSync(join(workspace.root, '.artifacts/vitest/adobe-suite/bench/adobe-suite.json')),
            steady: steady.success,
            zeroAllocViolation: refused(/zero-tolerance/u)(zeroAllocViolation),
            loosenedUpdate: refused(/floor-guard rejected loosened benchmark baseline/u)(loosenedUpdate),
            baselineUntouched: readFileSync(baselineFile, 'utf-8') === loosenedDisk,
            ledgerHeader: ledger.split('\n')[0],
            ledgerRegression: ledger.includes('zero-tolerance'),
        }).toStrictEqual({
            smoke: true,
            created: true,
            baselineExists: true,
            outputExists: true,
            steady: true,
            zeroAllocViolation: true,
            loosenedUpdate: true,
            baselineUntouched: true,
            ledgerHeader: 'timestamp\tcommit\tsuite\tbenchmark\tmetric\tbaseline\tcandidate\tdelta_pct\tp_value\tdecision\tvariable\tnotes',
            ledgerRegression: true,
        });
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
