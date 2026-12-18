import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import process from 'node:process';
import plugin from '@rasm/nx-vitest';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter, Record, Schema } from 'effect';
import { applyDaemonEnvFromClient } from 'nx/src/daemon/client/daemon-environment';
import { expect, vi } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*", "packages/*"] }' };
const A = { 'libs/a/package.json': '{ "name": "a", "type": "module" }' };

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { config: 'a Vite config stating test', files: { 'libs/a/vite.config.ts': 'export default { test: {} };\n' }, tested: { a: 'libs/a/vite.config.ts' } },
    { config: 'a Vitest config beside a Vite config it takes priority over', files: { 'libs/a/vite.config.ts': "import 'absent-vite-plugin';\n\nexport default { test: {} };\n", 'libs/a/vitest.config.ts': 'export default {};\n' }, tested: { a: 'libs/a/vitest.config.ts' } },
    { config: 'a Vite config stating no test', files: { 'libs/a/vite.config.ts': 'export default {};\n' }, tested: {} },
    { config: 'a Vitest config in a package the workspaces leave out', files: { 'outside/b/package.json': '{ "name": "b", "type": "module" }', 'outside/b/vitest.config.ts': 'export default {};\n' }, tested: {} },
])('tests the projects of $config through the config Vitest reads', async ({ files, tested }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, ...files }).graph(plugin);
    const tests = Record.map(
        Record.filter(graph.nodes, ({ data }) => 'test' in (data.targets ?? {})),
        ({ data }) => Schema.decodeUnknownSync(Schema.Struct({ config: Schema.String }))(data.targets?.['test']?.options).config,
    );

    expect(tests).toStrictEqual(tested);
});

test('refuses a root config whose inline project roots in a folder no project holds', async ({ workspace }) => {
    const graphed = workspace.write({ ...ROOT, 'vitest.config.ts': "export default { test: { projects: [{ test: { name: 'suite', root: 'tools/suite' } }] } };\n", 'tools/suite/a.test.ts': '' }).graph(plugin);

    await expect(graphed).rejects.toSatisfy(matchError(/^vitest\.config\.ts declares a project under tools\/suite, which no project root holds$/v));
});

test.for([
    { provider: 'enables', enabled: true, technologies: ['vitest', 'playwright'] },
    { provider: 'names and leaves disabled', enabled: false, technologies: ['vitest'] },
])('lists Playwright among the technologies of a project whose config $provider a Playwright browser provider', async ({ enabled, technologies }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': `import { playwright } from '@vitest/browser-playwright';\n\nexport default { test: { browser: { enabled: ${enabled}, provider: playwright(), instances: [{ browser: 'chromium' }] } } };\n` }).graph(plugin);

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
    { node: 'keeping a stated NODE_ENV', stated: 'production', seen: ['true', 'true', 'production'] },
    { node: 'setting NODE_ENV to test where none is stated', stated: undefined, seen: ['true', 'true', 'test'] },
])('loads the config under the TEST, VITEST, and NODE_ENV values vitest sets, $node', async ({ stated, seen }, { workspace }) => {
    vi.stubEnv('TEST', undefined);
    vi.stubEnv('VITEST', 'outer');
    vi.stubEnv('NODE_ENV', stated);
    const recorded = join(workspace.root, 'libs/a/seen.json');
    workspace.write({ ...ROOT, ...A, 'libs/a/vitest.config.ts': `import { writeFileSync } from 'node:fs';\n\nwriteFileSync(${Formatter.formatJson(recorded)}, JSON.stringify([process.env.TEST, process.env.VITEST, process.env.NODE_ENV]));\n\nexport default {};\n` });

    await workspace.graph(plugin);

    expect(Schema.decodeSync(Schema.String.pipe(Schema.Array, Schema.fromJsonString))(readFileSync(recorded, 'utf-8'))).toStrictEqual(seen);
});
