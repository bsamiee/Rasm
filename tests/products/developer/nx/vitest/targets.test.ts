import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import process from 'node:process';
import plugin from '@rasm/nx-vitest';
import { runExecutor } from '@rasm/nx-vitest/executors/run/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter, Record, Schema, Struct } from 'effect';
import { applyDaemonEnvFromClient } from 'nx/src/daemon/client/daemon-environment';
import { expect, vi } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*", "benchmarks/*", "packages/*"] }' };
const A = { 'libs/a/package.json': '{ "name": "a", "type": "module" }' };

const browserProject = (configuration: string) => `import { playwright } from '@vitest/browser-playwright';\n\nconst browser = () => ({ enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }] });\n\nexport default { test: ${configuration} };\n`;

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { config: 'a Vite config stating test', files: { 'libs/a/vite.config.ts': 'export default { test: {} };\n' }, configs: { a: 'libs/a/vite.config.ts' } },
    { config: 'a Vitest config beside a Vite config it takes priority over', files: { 'libs/a/vite.config.ts': "import 'absent-vite-plugin';\n\nexport default { test: {} };\n", 'libs/a/vitest.config.ts': 'export default {};\n' }, configs: { a: 'libs/a/vitest.config.ts' } },
    { config: 'a Vite config stating no test', files: { 'libs/a/vite.config.ts': 'export default {};\n' }, configs: {} },
    { config: 'a Vitest config in a package the workspaces leave out', files: { 'outside/b/package.json': '{ "name": "b", "type": "module" }', 'outside/b/vitest.config.ts': 'export default {};\n' }, configs: {} },
])('tests the projects of $config through the config Vitest reads', async ({ files, configs }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, ...files }).graph(plugin);
    const tests = Record.map(
        Record.filter(graph.nodes, ({ data }) => 'test' in (data.targets ?? {})),
        ({ data }) => Schema.decodeUnknownSync(Schema.Struct({ config: Schema.String }))(data.targets?.['test']?.options).config,
    );

    expect(tests).toStrictEqual(configs);
});

test('refuses a root config whose inline project roots in a folder no project holds', async ({ workspace }) => {
    const graphed = workspace.write({ ...ROOT, 'vitest.config.ts': "export default { test: { projects: [{ test: { name: 'suite', root: 'tools/suite' } }] } };\n", 'tools/suite/a.test.ts': '' }).graph(plugin);

    await expect(graphed).rejects.toSatisfy(matchError(/^vitest\.config\.ts declares a project under tools\/suite, which no project root holds$/v));
});

test.for([
    { provider: 'enables', enabled: true, technologies: ['vitest', 'playwright'] },
    { provider: 'names and leaves disabled', enabled: false, technologies: ['vitest'] },
])('lists Playwright among the technologies of a project whose config $provider a Playwright browser provider', async ({ enabled, technologies }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': browserProject(`{ browser: { ...browser(), enabled: ${enabled} } }`) }).graph(plugin);

    expect(graph.nodes['a']?.data.metadata?.technologies).toStrictEqual(technologies);
});

test('resolves the config again when another Nx client changes NODE_ENV while it loads', async ({ workspace, onTestFinished }) => {
    const previous = { ...process.env };
    const server = createServer((_request, response) => {
        applyDaemonEnvFromClient({ ...previous, NODE_ENV: 'test' });
        response.end();
    }).listen(0, '127.0.0.1');
    onTestFinished(() => {
        applyDaemonEnvFromClient(previous);
        const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
        server.closeAllConnections();
        return closed;
    });
    await once(server, 'listening');
    const { port } = await Schema.decodeUnknownPromise(Schema.Struct({ port: Schema.Int }))(server.address());
    workspace.write({
        ...ROOT,
        ...A,
        'libs/b/package.json': '{ "name": "b", "type": "module" }',
        'vitest.config.ts': `export default async () => {\n    const project = process.env.NODE_ENV === 'production' ? 'libs/a' : 'libs/b';\n    if (project === 'libs/a') await fetch('http://127.0.0.1:${port}');\n    return { test: { projects: [project] } };\n};\n`,
    });
    applyDaemonEnvFromClient({ ...previous, NODE_ENV: 'production' });

    const production = await workspace.graph(plugin);
    const tested = await workspace.graph(plugin);

    expect([production, tested].map(({ nodes }) => Record.keys(Record.filter(nodes, ({ data }) => 'test' in (data.targets ?? {}))))).toStrictEqual([['a'], ['b']]);
});

test.for([
    { node: 'keeping a stated NODE_ENV', nodeEnv: 'production', variables: ['true', 'true', 'production'] },
    { node: 'setting NODE_ENV to test where none is stated', nodeEnv: undefined, variables: ['true', 'true', 'test'] },
])('loads the config under the TEST, VITEST, and NODE_ENV values vitest sets, $node', async ({ nodeEnv, variables }, { workspace }) => {
    vi.stubEnv('TEST', undefined);
    vi.stubEnv('VITEST', 'outer');
    vi.stubEnv('NODE_ENV', nodeEnv);
    const recorded = join(workspace.root, 'libs/a/seen.json');
    workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': `import { writeFileSync } from 'node:fs';\n\nwriteFileSync(${Formatter.formatJson(recorded)}, JSON.stringify([process.env.TEST, process.env.VITEST, process.env.NODE_ENV]));\n\nexport default {};\n` });

    await workspace.graph(plugin);

    expect(Schema.decodeSync(Schema.String.pipe(Schema.Array, Schema.fromJsonString))(readFileSync(recorded, 'utf-8'))).toStrictEqual(variables);
});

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
    const result = await workspace.execute(runExecutor, { graph, project: 'a', target: 'test' });

    expect([targets?.['test']?.options, targets?.['bench']?.options]).toStrictEqual([expected, expected]);
    expect(targets?.['test']?.inputs).toContain('!{projectRoot}/**/*.measure.ts');
    expect(result).toMatchObject({ success: true });
});

test('gives Vitest its own row of the test target beside a playwright config', async ({ workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/playwright.config.ts': 'export default {};\n' }).graph(plugin);

    expect(graph.nodes['a']?.data.targets).toMatchObject({ test: { executor: 'nx:noop', dependsOn: [{ target: 'test--*', params: 'forward' }] }, 'test--vitest': { executor: '@rasm/nx-vitest:test', options: { config: 'libs/a/vitest.config.ts', projects: [''] } } });
});

test.for([
    { host: 'an installed application', metadata: { host: 'adobe' }, runs: { 'test-host': false } },
    { host: 'a browser', metadata: { host: 'browser' }, runs: { test: true } },
    { host: 'none', metadata: {}, runs: { test: true } },
])('runs the suite of a package whose host is $host under the target and with the caching of $runs', async ({ metadata, runs }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': Formatter.formatJson({ name: 'a', type: 'module', nx: { metadata } }), 'libs/a/vitest.config.ts': 'export default {};\n', 'libs/a/a.test.ts': '' }).graph(plugin);
    const suites = Struct.pick(graph.nodes['a']?.data.targets ?? {}, ['test', 'test-host']);

    expect(Record.map(suites, Struct.get('cache'))).toStrictEqual(runs);
});

test.for([
    { metadata: '{ "host": "adobe" }', ecosystem: 'adobe' },
    { metadata: '{}', ecosystem: undefined },
])('reports a benchmark project with metadata $metadata under its host ecosystem', async ({ metadata, ecosystem }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, 'benchmarks/suite/package.json': `{ "name": "suite", "type": "module", "nx": { "metadata": ${metadata} } }`, 'benchmarks/suite/vitest.config.ts': 'export default {};\n', 'benchmarks/suite/sum.bench.ts': 'export {};\n' }).graph(plugin);

    expect(Schema.decodeUnknownSync(Schema.Struct({ ecosystem: Schema.optionalKey(Schema.String) }))(graph.nodes['suite']?.data.targets?.['bench']?.options).ecosystem).toStrictEqual(ecosystem);
});
