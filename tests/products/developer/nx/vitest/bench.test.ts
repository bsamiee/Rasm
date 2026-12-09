import { existsSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-vitest';
import { run } from '@rasm/nx-vitest/executors/run/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect } from 'vitest';
import { installVitest } from '#/installed';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const BENCHMARK_FILE = "import { it } from 'vitest';\n\nit('adds', ({ bench }) => bench('sum', () => 1 + 1).run({ iterations: 1, time: 1, warmupIterations: 0, warmupTime: 0 }));\n";

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('benchmark runs', () => {
    it('runs a real Vitest 5 benchmark file cleanly for a standalone project', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/a/vitest.config.ts': 'export default {};\n',
                'libs/a/sum.bench.ts': BENCHMARK_FILE,
            })
            .graph(plugin);

        await expect(workspace.execute(run, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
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

        const result = await workspace.execute(run, { graph, project: 'a', target: 'bench' });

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

        await expect(workspace.execute(run, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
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

        await expect(workspace.execute(run, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: false });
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

        await expect(workspace.execute(run, { graph, project: 'a', target: 'bench' })).resolves.toMatchObject({ success: true });
    });
});
