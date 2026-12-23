import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import plugin from '@rasm/nx-vitest';
import { bench } from '@rasm/nx-vitest/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Schema } from 'effect';
import { expect } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*", "benchmarks/*"] }' };
const RESTORED = { npm: 'exit 0', npx: 'exit 0' };
const OUTPUT = { outputPath: '.artifacts/vitest/{projectName}' };

// --- [TESTS] ---------------------------------------------------------------------------

test('runs the benchmarks of the selected package alone, named by their file and test, under a shared configuration', { timeout: 120_000 }, async ({ workspace }) => {
    const graph = await workspace
        .install(import.meta.resolve('@rasm/bench/package.json'))
        .write({
            ...ROOT,
            'benchmarks/vitest.config.ts': "import { benchConfig } from '@rasm/bench/vitest';\n\nexport default benchConfig(import.meta.dirname, { benchmark: '**/package.json' });\n",
            'benchmarks/a/package.json': '{ "name": "a", "private": true, "type": "module", "devDependencies": { "vitest": "*" } }',
            'benchmarks/a/a.test.ts': "throw new Error('portable test ran in benchmark mode');\n",
            'benchmarks/a/nested/a.bench.ts':
                "import { Workload } from '@rasm/bench/workload';\nimport { expect, it } from 'vitest';\n\nit('adds', ({ bench }) => Workload.measure(bench, [[2, [3, 9]]], (workload) => [workload('sum', { work: (terms) => terms.reduce((total, n) => total + n, 0), verify: (sum) => expect(sum).toBe(12) })], { time: 0, warmupTime: 0 }));\n",
            'benchmarks/b/package.json': '{ "name": "b", "private": true, "type": "module", "devDependencies": { "vitest": "*" } }',
            'benchmarks/b/b.browser.bench.ts': "throw new Error('sibling browser benchmark ran');\n",
        })
        .commands(RESTORED)
        .graph(plugin, OUTPUT);
    workspace.committed();

    await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' }, { noiseFloorNs: 1e9 })).resolves.toMatchObject({ success: true });

    const { base, head } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ base: Suite, head: Suite })))(readFileSync(join(workspace.root, '.artifacts/vitest/a/bench/a.json'), 'utf-8'));
    const expected = ['nested/a.bench.ts > adds > adds > sum 2'];

    expect([base, head].map(({ benchmarks }) => benchmarks.map(({ name }) => name))).toStrictEqual([expected, expected]);
});

test('fails with the error a benchmark throws', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            'libs/a/package.json': '{ "name": "a", "type": "module" }',
            'libs/a/vitest.config.ts': 'export default {};\n',
            'libs/a/broken.bench.ts': `import { it } from 'vitest';\n\nit('throws', ({ bench }) => bench('boom', () => { throw new Error('boom'); }).run({ iterations: 2, time: 0, warmupIterations: 0, warmupTime: 0 }));\n`,
        })
        .commands(RESTORED)
        .graph(plugin);
    workspace.committed();

    await expect(workspace.execute(bench, { graph, project: 'a', target: 'bench' })).rejects.toSatisfy(matchError(/boom/v));
});
