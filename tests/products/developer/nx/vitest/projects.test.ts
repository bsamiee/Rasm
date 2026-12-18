import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import process from 'node:process';
import plugin from '@rasm/nx-vitest';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { applyDaemonEnvFromClient } from 'nx/src/daemon/client/daemon-environment';
import { describe, expect, vi } from 'vitest';
import { installVitest } from '#/install-vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('projects a Vitest configuration infers', () => {
    it.for([
        { case: 'Vite config stating test', files: { 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vite.config.ts': 'export default { test: {} };\n' }, config: 'libs/a/vite.config.ts' },
        { case: 'Vitest config beside Vite config it takes priority over', files: { 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vite.config.ts': "import 'absent-vite-plugin';\n\nexport default { test: {} };\n", 'libs/a/vitest.config.ts': 'export default {};\n' }, config: 'libs/a/vitest.config.ts' },
    ])('runs vitest over config of $case', async ({ files, config }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, ...files }).graph(plugin);

        expect(graph.nodes['a']?.data.targets?.['test']?.options).toStrictEqual({ config, projects: [''] });
    });

    it.for([
        { case: 'package.json workspaces leave out', files: { 'outside/a/package.json': '{"name":"a","type":"module"}', 'outside/a/vitest.config.ts': 'export default {};\n' } },
        { case: 'Vite config stating no test', files: { 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vite.config.ts': 'export default {};\n' } },
    ])('infers no test target beside $case', async ({ files }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, ...files }).graph(plugin);

        expect(Record.values(graph.nodes).filter(({ data }) => 'test' in { ...data.targets })).toStrictEqual([]);
    });
});

describe('a root configuration listing projects', () => {
    it('refuses a root configuration whose inline project roots in a folder no project holds', async ({ workspace }) => {
        const graphed = workspace.write({ ...ROOT, 'vitest.config.ts': "export default { test: { projects: [{ test: { name: 'suite', root: 'tools/suite' } }] } };\n", 'tools/suite/a.test.ts': '' }).graph(plugin);

        await expect(graphed).rejects.toSatisfy(matchError(/^vitest\.config\.ts declares a project under tools\/suite, which no project root holds$/v));
    });
});

describe('browser suites', () => {
    it('declares on each suite only its own projects screenshot folder, and no suite the html report the whole run writes', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'libs/a/package.json': '{"name":"a","type":"module"}',
                'libs/b/package.json': '{"name":"b","type":"module"}',
                'vitest.config.ts': `import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { reporters: [['html', { outputFile: 'report/index.html' }]], projects: [${['a', 'b'].map((name) => `{ test: { name: '${name}', root: 'libs/${name}', browser: { enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }], screenshotDirectory: 'shots/${name}' } } }`).join(', ')}] } };\n`,
            })
            .graph(plugin);
        const declared = (name: string) => graph.nodes[name]?.data.targets?.['test']?.outputs?.filter((output) => output.includes('shots') || output.includes('report'));

        expect([declared('a'), declared('b')]).toStrictEqual([['{workspaceRoot}/libs/a/shots/a'], ['{workspaceRoot}/libs/b/shots/b']]);
    });

    it.for([
        { mode: 'on', outputs: ['{workspaceRoot}/libs/ui/traces'] },
        { mode: 'retain-on-failure', outputs: [] },
    ])('declares the trace folder a passing run writes under mode $mode', async ({ mode, outputs }, { workspace }) => {
        const config = `import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { browser: { enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }], trace: { mode: '${mode}', tracesDir: 'traces' } } } };\n`;

        const graph = await workspace.write({ ...ROOT, 'libs/ui/package.json': '{"name":"ui","type":"module"}', 'libs/ui/vitest.config.ts': config }).graph(plugin);

        expect(graph.nodes['ui']?.data.targets?.['test']?.outputs?.filter((output) => output.includes('traces'))).toStrictEqual(outputs);
    });

    it.for([
        { case: 'enables a browser provider', config: "import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { browser: { enabled: true, provider: playwright(), instances: [{ browser: 'chromium' }] } } };\n", technologies: ['vitest', 'playwright'] },
        { case: 'names a browser provider it leaves disabled', config: "import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { browser: { enabled: false, provider: playwright(), instances: [{ browser: 'chromium' }] } } };\n", technologies: ['vitest'] },
    ])('records browser technologies in metadata with zero host:* tags where its Vitest config $case', async ({ config, technologies }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/ui/package.json': '{"name":"ui","type":"module"}', 'libs/ui/vitest.config.ts': config }).graph(plugin);

        expect(graph.nodes['ui']?.data.targets?.['test']).toBeDefined();
        expect(graph.nodes['ui']?.data.metadata?.technologies).toStrictEqual(technologies);
        expect((graph.nodes['ui']?.data.tags ?? []).filter((tag) => tag.startsWith('host:') || tag.startsWith('technology:'))).toStrictEqual([]);
    });
});

describe('test mode', () => {
    it('recomputes the suite when another Nx client changes NODE_ENV during resolution', async ({ workspace, onTestFinished }) => {
        const previous = { ...process.env };
        onTestFinished(() => {
            applyDaemonEnvFromClient(previous);
        });
        const server = createServer((_request, response) => {
            applyDaemonEnvFromClient({ ...previous, NODE_ENV: 'test' });
            response.end();
        }).listen(0, '127.0.0.1');
        onTestFinished(() => {
            const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
            server.closeAllConnections();
            return closed;
        });
        await once(server, 'listening');
        const { port } = await Schema.decodeUnknownPromise(Schema.Struct({ port: Schema.Int }))(server.address());
        workspace.write({
            ...ROOT,
            'libs/a/package.json': '{"name":"a","type":"module"}',
            'libs/b/package.json': '{"name":"b","type":"module"}',
            'vitest.config.ts': `export default async () => {
    const project = process.env.NODE_ENV === 'production' ? 'libs/a' : 'libs/b';
    if (project === 'libs/a') await fetch('http://127.0.0.1:${port}');
    return { test: { projects: [project] } };
};\n`,
        });
        applyDaemonEnvFromClient({ ...previous, NODE_ENV: 'production' });

        const production = await workspace.graph(plugin);
        const test = await workspace.graph(plugin);

        expect([production.nodes['a']?.data.targets?.['test']?.options, test.nodes['b']?.data.targets?.['test']?.options]).toStrictEqual([
            { config: 'vitest.config.ts', projects: ['a'] },
            { config: 'vitest.config.ts', projects: ['b'] },
        ]);
    });

    it.for([
        { case: 'keeping a stated NODE_ENV', stated: 'production', seen: ['true', 'true', 'production'] },
        { case: 'setting NODE_ENV test where none is stated', stated: undefined, seen: ['true', 'true', 'test'] },
    ])('loads the configuration under the TEST, VITEST, and NODE_ENV values vitest sets, $case', async ({ stated, seen }, { workspace }) => {
        vi.stubEnv('TEST', undefined);
        vi.stubEnv('VITEST', 'outer');
        vi.stubEnv('NODE_ENV', stated);
        workspace.write({
            ...ROOT,
            'libs/a/package.json': '{"name":"a","type":"module"}',
            'libs/a/vitest.config.ts': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(new URL('seen.json', import.meta.url), JSON.stringify([process.env.TEST, process.env.VITEST, process.env.NODE_ENV]));\n\nexport default {};\n",
        });

        await workspace.graph(plugin);

        expect(Schema.decodeSync(Json)(readFileSync(join(workspace.root, 'libs/a/seen.json'), 'utf-8'))).toStrictEqual(seen);
    });
});

describe('benchmark inference', () => {
    it.for([
        { case: 'matches a custom benchmark.include pattern', files: { 'libs/a/perf/fast.perf.ts': '' }, inferred: true },
        { case: 'ignores files outside custom benchmark.include', files: { 'libs/a/sum.bench.ts': '' }, inferred: false },
        { case: 'omits files excluded by benchmark.exclude', files: { 'libs/a/perf/ignored.perf.ts': '' }, inferred: false },
    ])('respects config-derived benchmark.include and benchmark.exclude when it $case', async ({ files, inferred }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': "export default { test: { benchmark: { include: ['perf/**/*.perf.ts'], exclude: ['perf/ignored.perf.ts'] } } };\n", ...files }).graph(plugin);

        expect('bench' in { ...graph.nodes['a']?.data.targets }).toBe(inferred);
    });

    it('drops benchmark.include patterns that traverse outside the workspace via internal parent segments', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': "export default { test: { benchmark: { include: ['sub/../../../../outside/*.bench.ts', 'perf/*.bench.ts'] } } };\n", 'libs/a/perf/fast.bench.ts': '' }).graph(plugin);

        expect(graph.nodes['a']?.data.targets?.['bench']?.inputs).toContain('{workspaceRoot}/libs/a/perf/*.bench.ts');
        expect(graph.nodes['a']?.data.targets?.['bench']?.inputs).not.toContainEqual(expect.stringContaining('outside'));
    });

    it('supports benchTargetName and does not duplicate test projects when benchmark.enabled is true', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': 'export default { test: { benchmark: { enabled: true } } };\n', 'libs/a/a.bench.ts': '' }).graph(plugin, { benchTargetName: 'benchmark' });

        expect(graph.nodes['a']?.data.targets?.['test']).toBeUndefined();
        expect(graph.nodes['a']?.data.targets?.['benchmark']?.options).toStrictEqual({ config: 'libs/a/vitest.config.ts', projects: [''] });
        expect(graph.nodes['a']?.data.targets?.['bench']).toBeUndefined();
    });

    it('resolves benchmark.include relative to test.dir when configured outside the project root folder', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/a/package.json': '{"name":"a","type":"module"}', 'libs/a/vitest.config.ts': "export default { test: { dir: './perf', benchmark: { include: ['*.bench.ts'] } } };\n", 'libs/a/perf/fast.bench.ts': '' }).graph(plugin);

        expect(graph.nodes['a']?.data.targets?.['bench']?.options).toStrictEqual({ config: 'libs/a/vitest.config.ts', projects: [''] });
        expect(graph.nodes['a']?.data.targets?.['bench']?.inputs).toContain('{workspaceRoot}/libs/a/perf/*.bench.ts');
    });

    it('emits batched test--vitest under an nx:noop test aggregate when a sibling playwright.config.* sits beside the project root', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'libs/hybrid/package.json': '{"name":"hybrid","type":"module"}', 'libs/hybrid/vitest.config.ts': 'export default {};\n', 'libs/hybrid/playwright.config.ts': 'export default {};\n' }).graph(plugin);

        expect(
            Record.keys(graph.nodes['hybrid']?.data.targets ?? {})
                .filter((name) => name.startsWith('test'))
                .toSorted(),
        ).toStrictEqual(['test', 'test--vitest']);
        expect(graph.nodes['hybrid']?.data.targets?.['test']).toMatchObject({ executor: 'nx:noop', dependsOn: [{ target: 'test--*', params: 'forward' }] });
        expect(graph.nodes['hybrid']?.data.targets?.['test--vitest']).toMatchObject({ executor: '@rasm/nx-vitest:test', options: { config: 'libs/hybrid/vitest.config.ts', projects: [''] } });
    });

    it('resolves the host ecosystem option from project metadata', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*","benchmarks/*"]}',
                'benchmarks/headless/package.json': '{"name":"headless","type":"module"}',
                'benchmarks/headless/vitest.config.ts': 'export default {};',
                'benchmarks/headless/sum.bench.ts': '',
                'benchmarks/host/package.json': '{"name":"host","type":"module","nx":{"metadata":{"host":"fixture"}}}',
                'benchmarks/host/vitest.config.ts': 'export default {};',
                'benchmarks/host/sum.bench.ts': '',
            })
            .graph(plugin);

        expect(graph.nodes['headless']?.data.tags ?? []).toStrictEqual(['bench:headless', 'npm:public']);
        expect(graph.nodes['host']?.data.tags ?? []).toStrictEqual(['bench:host', 'npm:public']);
        expect(graph.nodes['headless']?.data.targets?.['bench']?.options).not.toHaveProperty('ecosystem');
        expect(graph.nodes['host']?.data.targets?.['bench']?.options).toMatchObject({ ecosystem: 'fixture' });
    });
});
