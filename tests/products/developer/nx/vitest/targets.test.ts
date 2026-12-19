import plugin from '@rasm/nx-vitest';
import { run } from '@rasm/nx-vitest/executors/run/executor';
import { Record, Schema } from 'effect';
import { expect } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*", "benchmarks/*"] }' };
const A = { 'libs/a/package.json': '{ "name": "a", "type": "module" }' };
const browserProject = (configuration: string) => `import { playwright } from '@vitest/browser-playwright';\n\nconst browser = () => ({ enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }] });\n\nexport default { test: ${configuration} };\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

test('caches for each suite the screenshot folder of its own project alone, and for no suite the report the whole run writes', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            ...A,
            'libs/b/package.json': '{ "name": "b", "type": "module" }',
            'vitest.config.ts': browserProject("{ reporters: [['html', { outputFile: 'report/index.html' }]], projects: ['a', 'b'].map((name) => ({ test: { name, root: 'libs/' + name, browser: { ...browser(), screenshotDirectory: 'shots/' + name } } })) }"),
        })
        .graph(plugin);

    expect(['a', 'b'].map((name) => graph.nodes[name]?.data.targets?.['test']?.outputs?.filter((output) => /report|shots/v.test(output)))).toStrictEqual([['{workspaceRoot}/libs/a/shots/a'], ['{workspaceRoot}/libs/b/shots/b']]);
});

test.for([
    { mode: 'on', outputs: ['{workspaceRoot}/libs/a/traces'] },
    { mode: 'retain-on-failure', outputs: [] },
])('caches the trace folder a passing run writes under trace mode $mode', async ({ mode, outputs }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': browserProject(`{ browser: { ...browser(), trace: { mode: '${mode}', tracesDir: 'traces' } } }`) }).graph(plugin);

    expect(graph.nodes['a']?.data.targets?.['test']?.outputs?.filter((output) => output.includes('traces'))).toStrictEqual(outputs);
});

test.for([
    { file: 'perf/fast.perf.ts', place: 'a custom benchmark.include matches', benchmark: "{ include: ['perf/**/*.perf.ts'], exclude: ['perf/ignored.perf.ts'] }", dir: '.', benched: true },
    { file: 'fast.bench.ts', place: 'the default include matches outside a custom benchmark.include', benchmark: "{ include: ['perf/**/*.perf.ts'] }", dir: '.', benched: false },
    { file: 'perf/ignored.perf.ts', place: 'benchmark.exclude names', benchmark: "{ include: ['perf/**/*.perf.ts'], exclude: ['perf/ignored.perf.ts'] }", dir: '.', benched: false },
    { file: 'perf/fast.bench.ts', place: 'benchmark.include matches below test.dir', benchmark: "{ include: ['*.bench.ts'] }", dir: './perf', benched: true },
    { file: 'fast.bench.ts', place: 'benchmark.include matches outside test.dir', benchmark: "{ include: ['*.bench.ts'] }", dir: './perf', benched: false },
])('benchmarks a project holding $file where $place: $benched', async ({ file, benchmark, dir, benched }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, [`libs/a/${file}`]: 'export {};\n', 'libs/a/vitest.config.ts': `export default { test: { dir: '${dir}', benchmark: ${benchmark} } };\n` }).graph(plugin);

    expect('bench' in (graph.nodes['a']?.data.targets ?? {})).toBe(benched);
});

test('infers separate targets and runs only tests under the test target of a benchmark-enabled project', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            ...A,
            'libs/a/vitest.config.ts': "export default { test: { benchmark: { enabled: true, include: ['**/*.measure.ts'] } } };\n",
            'libs/a/a.measure.ts': "throw new Error('benchmark module reached during the test task');\n",
            'libs/a/a.test.ts': "import { expect, test } from 'vitest';\n\ntest('runs outside the benchmark pool', ({ task }) => expect(task.meta.benchmark).toBeUndefined());\n",
        })
        .graph(plugin);
    const targets = graph.nodes['a']?.data.targets;
    const expected = { config: 'libs/a/vitest.config.ts', projects: [''] };
    const result = await workspace.execute(run, { graph, project: 'a', target: 'test' });

    expect([targets?.['test']?.options, targets?.['bench']?.options]).toStrictEqual([expected, expected]);
    expect(targets?.['test']?.inputs).toContain('!{projectRoot}/**/*.measure.ts');
    expect(result).toMatchObject({ success: true });
});

test('splits Vitest into test--vitest beside a playwright config, under the test target', async ({ workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/playwright.config.ts': 'export default {};\n' }).graph(plugin);
    const targets = graph.nodes['a']?.data.targets ?? {};

    expect([
        Record.keys(targets)
            .filter((name) => name.startsWith('test'))
            .toSorted(),
        targets['test--vitest']?.options,
    ]).toStrictEqual([['test', 'test--vitest'], { config: 'libs/a/vitest.config.ts', projects: [''] }]);
});

test.for([
    { metadata: '{ "host": "adobe" }', ecosystem: 'adobe' },
    { metadata: '{}', ecosystem: undefined },
])('reports a benchmark project with metadata $metadata under its host ecosystem', async ({ metadata, ecosystem }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, 'benchmarks/suite/package.json': `{ "name": "suite", "type": "module", "nx": { "metadata": ${metadata} } }`, 'benchmarks/suite/vitest.config.ts': 'export default {};\n', 'benchmarks/suite/sum.bench.ts': 'export {};\n' }).graph(plugin);

    expect(Schema.decodeUnknownSync(Schema.Struct({ ecosystem: Schema.optionalKey(Schema.String) }))(graph.nodes['suite']?.data.targets?.['bench']?.options).ecosystem).toStrictEqual(ecosystem);
});
