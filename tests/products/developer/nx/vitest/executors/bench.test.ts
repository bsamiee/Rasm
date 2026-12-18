import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import plugin from '@rasm/nx-vitest';
import { bench } from '@rasm/nx-vitest/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Schema } from 'effect';
import { expect, vi } from 'vitest';
import { version } from 'vitest/node';
import { test } from '#/vitest-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*", "benchmarks/*"] }' };
const OUTPUT = { outputPath: '.artifacts/vitest/{projectName}' };
const RUN = '{ iterations: 2, time: 0, warmupIterations: 0, warmupTime: 0 }';

// --- [OPERATIONS] ----------------------------------------------------------------------

const written = (root: string, project: string) => Schema.decodeSync(Schema.fromJsonString(Suite))(readFileSync(join(root, '.artifacts/vitest', project, 'bench', `${project}.json`), 'utf-8'));
const metered = (metric: string) => `import { pid } from 'node:process';\nimport { it } from 'vitest';\n\nit('metered', ({ bench, task }) => {\n    Object.assign(task.meta, { benchmarks: { kernel: { digest: 'ok', metrics: { ${metric} } } } });\n    return bench('kernel', () => 1 + 1).run(${RUN});\n});\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

test('runs the benchmarks of the selected package alone, named by their file and test, under a shared configuration', async ({ workspace }) => {
    const graph = await workspace
        .install(import.meta.resolve('@rasm/bench/package.json'))
        .write({
            ...ROOT,
            'benchmarks/vitest.config.ts': "import { benchConfig } from '@rasm/bench/vitest';\n\nexport default benchConfig(import.meta.dirname, { benchmark: '**/package.json' });\n",
            'benchmarks/a/package.json': '{ "name": "a", "private": true, "type": "module", "devDependencies": { "vitest": "*" } }',
            'benchmarks/a/a.test.ts': "throw new Error('portable test ran in benchmark mode');\n",
            'benchmarks/a/nested/a.bench.ts':
                "import { Workload } from '@rasm/bench/workload';\nimport { expect, it } from 'vitest';\n\nit('adds', ({ bench }) => Workload.measure(bench, [[2, [3, 9]]], (workload) => [workload('sum', { work: (terms) => terms.reduce((total, n) => total + n, 0), verify: (sum) => expect(sum).toBe(12) })]));\n",
            'benchmarks/b/package.json': '{ "name": "b", "private": true, "type": "module", "devDependencies": { "vitest": "*" } }',
            'benchmarks/b/b.browser.bench.ts': "throw new Error('sibling browser benchmark ran');\n",
        })
        .graph(plugin, OUTPUT);

    await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench', configuration: 'smoke' })).resolves.toMatchObject({ success: true });
    expect(written(workspace.root, 'a').benchmarks.map(({ name }) => name)).toStrictEqual(['nested/a.bench.ts > adds > adds > sum 2']);
});

test('fails with the error a benchmark throws', async ({ workspace }) => {
    const graph = await workspace
        .write({ ...ROOT, 'libs/a/package.json': '{ "name": "a", "type": "module" }', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/broken.bench.ts': `import { it } from 'vitest';\n\nit('throws', ({ bench }) => bench('boom', () => { throw new Error('boom'); }).run(${RUN}));\n` })
        .graph(plugin);

    await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).rejects.toSatisfy(matchError(/boom/v));
});

test('merges the samples of every fresh-process round into the suite it writes', async ({ workspace }) => {
    const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{ "name": "a", "type": "module" }', 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/process.bench.ts': metered('process_id: { samples: [pid] }') }).graph(plugin, OUTPUT);

    await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench', configuration: 'update' }, { rounds: 3 })).resolves.toMatchObject({ success: true });
    expect(written(workspace.root, 'a').benchmarks.map(({ metrics }) => new Set(metrics['process_id']?.samples).size)).toStrictEqual([3]);
});

test('stores the baseline of a host benchmark under its ecosystem, host, and the Node, V8, and Vitest releases, and gates later runs on it', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            'benchmarks/suite/package.json': '{ "name": "suite", "type": "module", "nx": { "metadata": { "host": "adobe" } } }',
            'benchmarks/suite/vitest.config.ts': 'export default {};\n',
            'benchmarks/suite/kernel.bench.ts': metered("leaked_handles: { samples: [Number(process.env['LEAKED'] ?? 0)], budget: 'zero-tolerance' }"),
        })
        .graph(plugin, OUTPUT);
    const task = { graph, project: 'suite', target: 'bench' };
    const host = join(workspace.root, 'benchmarks/baselines/adobe', [platform, arch, availableParallelism()].join('-'));

    await expect(workspace.execute(bench, task, { rounds: 1 })).rejects.toSatisfy(matchError(/--updateBaseline/v));

    const unstored = existsSync(host);
    await workspace.execute(bench, { ...task, configuration: 'update' }, { rounds: 1 });
    workspace.committed();
    const toolchains = readdirSync(host);
    const held = await workspace.execute(bench, task, { rounds: 1 });
    vi.stubEnv('LEAKED', '1');

    await expect(workspace.execute(bench, task, { rounds: 1 })).rejects.toSatisfy(matchError(/zero-tolerance/v));
    expect([unstored, toolchains.map(decodeURIComponent), readdirSync(join(host, ...toolchains)), held]).toMatchObject([false, [['node', versions.node, 'v8', versions.v8, 'vitest', version].join('-')], ['suite.json'], { success: true }]);
});

test('reads the suites a provider writes in place of the samples Vitest reports, refusing a run they do not cover', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            'libs/a/package.json': '{ "name": "a", "type": "module", "nx": { "metadata": { "host": "fixture" } } }',
            'libs/a/vitest.config.ts': 'export default {};\n',
            'libs/a/app.bench.ts': `import { mkdirSync, writeFileSync } from 'node:fs';\nimport { arch, env, platform } from 'node:process';\nimport { it } from 'vitest';\n\nit('provider', async ({ bench }) => {\n    await bench('kernel', () => 1 + 1).run({ retainSamples: false, ...${RUN} });\n    if (env.WRITES !== '0') {\n        mkdirSync(new URL('../../artifacts/', import.meta.url), { recursive: true });\n        writeFileSync(new URL('../../artifacts/app.json', import.meta.url), JSON.stringify({ ecosystem: 'fixture', suite: 'app', host: { platform, arch }, benchmarks: [{ name: 'kernel', digest: 'verified', metrics: { host_ms: { samples: [2, 3, 4], unit: 'ms' } } }] }));\n    }\n});\n`,
            'artifacts/stale.json': '{}',
        })
        .graph(plugin, OUTPUT);
    const task = { graph, project: 'a', target: 'bench' };
    const options = { suiteArtifactsDir: 'artifacts', rounds: 1 };

    await expect(workspace.execute(bench, task, options)).resolves.toMatchObject({ success: true });
    expect([written(workspace.root, 'a'), existsSync(join(workspace.root, 'artifacts/stale.json'))]).toMatchObject([{ benchmarks: [{ name: 'app > kernel', digest: 'verified', metrics: { host_ms: { samples: [2, 3, 4] } } }] }, false]);

    vi.stubEnv('WRITES', '0');

    await expect(workspace.execute(bench, task, options)).rejects.toSatisfy(matchError(/do not cover the measured/v));
});
