import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, utimesSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { DependencyType, parseJson, type TargetConfiguration } from '@nx/devkit';
import { infer } from '@rasm/nx/inference';
import manifest from '@rasm/nx/package.json' with { type: 'json' };
import { it } from '@rasm/testing/nx';
import { Cause, Effect, Record } from 'effect';
import type { GraphJson } from 'nx/src/command-line/graph/graph';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AGGREGATES = ['test', 'bench'];
const LINKED_ROOT = 'linked';

const provider = {
    'package.json': '{ "name": "repo", "private": true, "workspaces": ["app", "tools/*"] }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
    'app/package.json': '{ "name": "app", "private": true }',
    'tools/runner/package.json': '{ "name": "@fixture/runner", "executors": "./executors.json", "imports": { "#/*": "./*.ts" }, "dependencies": { "@fixture/shared": "workspace:*" } }',
    'tools/runner/executors.json': '{ "executors": { "run": { "implementation": "./dist/executors/run/executor", "schema": "./executors/run/schema.json" } } }',
    'tools/runner/executors/run/schema.json': '{ "version": 2 }',
    'tools/runner/executors/run/script.py': 'print(1)\n',
    'tools/runner/executors/run/executor.ts': "import { shared } from '@fixture/shared';\nexport default async () => ({ success: shared > 0, late: await import('#/late') });\n",
    'tools/runner/late.ts': 'export const late = 1;\n',
    'tools/runner/plugin.ts': "import { shared } from '@fixture/shared';\nexport const name = shared;\n",
    'tools/shared/package.json': '{ "name": "@fixture/shared", "exports": { ".": "./index.ts" }, "dependencies": { "@fixture/deep": "workspace:*" } }',
    'tools/shared/index.ts': "export { deep as shared } from '@fixture/deep';\n",
    'tools/shared/unread.ts': 'export const unread = 1;\n',
    'tools/deep/package.json': '{ "name": "@fixture/deep", "exports": { ".": "./index.ts" } }',
    'tools/deep/index.ts': 'export const deep = 1;\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const stating = (targets: Readonly<Record<string, TargetConfiguration>>) =>
    infer(import.meta.url, 'app/package.json', function* (files) {
        yield* Effect.void;
        return files.map((file) => [file, { projects: { app: { root: 'app', metadata: { technologies: ['fixture'] }, targets: { ...targets } } } }]);
    });

const executing = (executor: string) => stating({ 'check--runner': { executor, inputs: ['default'] }, 'check--shell': { executor: 'nx:run-commands', options: { command: 'true' }, inputs: ['default'] }, 'nx-release-publish': { executor, inputs: ['default'] } });

const reading = (sources: readonly string[], module = import.meta.url) =>
    infer(module, 'tool.lock', function* (files, { workspaceRoot, memoize }) {
        const { read } = yield* memoize(
            'tool.lock',
            Effect.sync(() => ({ sources, installed: [join(workspaceRoot, 'installed.json')], read: readFileSync(join(workspaceRoot, 'read.txt'), 'utf-8') })),
        );
        return files.map((file) => [file, { projects: { lib: { root: 'lib', name: 'lib', metadata: { description: read } } } }]);
    });

const inferred = async ({ createNodes: [, nodes] }: ReturnType<typeof stating>, workspaceRoot: string) => {
    const [[, { projects }] = ['', {}]] = await nodes(['app/package.json'], {}, { workspaceRoot, nxJsonConfiguration: {} });
    return projects?.['app']?.targets ?? {};
};

const linking = (sourceFile: string) =>
    infer(import.meta.url, '**/project.json', function* (files, { link }) {
        yield* link(() => [{ source: 'lib', target: 'app', type: DependencyType.static, sourceFile }]);
        return files.map((file) => [file, { projects: { [dirname(file)]: {} } }]);
    });

const { createNodes: refusing } = infer(import.meta.url, '**/project.json', function* (files, workspace) {
    return yield* workspace.forEach(files, (file) => (file.startsWith('refused/') ? new Cause.NoSuchElementError(file) : Effect.sync(() => ({ projects: { [dirname(file)]: { metadata: { description: workspace.input(dirname(file)) } } } }))));
});

const linked = (scope: string) => `${LINKED_ROOT}/${scope}.txt`;

const linkedFiles = (files: readonly string[]) => files.filter((file) => file.startsWith(`${LINKED_ROOT}/`)).toSorted();

const scopedPlugin = (scope: string) => {
    const targets = Record.fromIterableWith(AGGREGATES, (verb) => [`${verb}--${scope}`, { command: 'node --version', inputs: [`{workspaceRoot}/${linked(scope)}`], metadata: { standalone: scope === 'host' } }]);
    return [
        `./${scope}.mjs`,
        `import { infer } from ${JSON.stringify(import.meta.resolve('@rasm/nx/inference'))};
export const { createNodes } = infer(import.meta.url, 'app/package.json', function* (files) {
    return files.map((file) => [file, { projects: { app: { targets: ${JSON.stringify(targets)} } } }]);
});\n`,
    ] as const;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('executor inputs', () => {
    it.for(['check--runner', 'check', 'nx-release-publish'])('app:%s hashes the modules its executor loads from every workspace package, and no other file of them', async (target, { workspace }) => {
        const graph = await workspace
            .write(provider)
            .install(...['runner', 'shared', 'deep'].map((tool) => pathToFileURL(join(workspace.root, 'tools', tool, 'package.json')).href))
            .graph(executing('@fixture/runner:run'));

        const { files } = await workspace.planned(graph, 'app', target, true);

        expect(files.filter((file) => file.startsWith('tools/')).toSorted()).toStrictEqual(['tools/deep/index.ts', 'tools/runner/executors/run/executor.ts', 'tools/runner/executors/run/schema.json', 'tools/runner/executors/run/script.py', 'tools/runner/late.ts', 'tools/shared/index.ts']);
    });

    it('a target of another executor hashes none of them', async ({ workspace }) => {
        const graph = await workspace
            .write(provider)
            .install(pathToFileURL(join(workspace.root, 'tools/runner/package.json')).href)
            .graph(executing('@fixture/runner:run'));

        const { files } = await workspace.planned(graph, 'app', 'check--shell', true);

        expect(files.filter((file) => file.startsWith('tools/'))).toStrictEqual([]);
    });

    it.for([
        { case: 'installed from outside the workspace', base: {}, executor: `${manifest.name}:clean`, installed: [fileURLToPath(import.meta.resolve('@rasm/nx/package.json'))] },
        { case: 'installed in node_modules with a project.json', base: { 'node_modules/@fixture/runner/package.json': '{ "name": "@fixture/runner" }', 'node_modules/@fixture/runner/project.json': '{}' }, executor: '@fixture/runner:run', installed: [] },
        { case: 'held by no workspace member', base: { 'package.json': '{ "name": "repo", "private": true, "workspaces": ["app"] }' }, executor: '@fixture/runner:run', installed: ['tools/runner/package.json'] },
        { case: 'resolving nowhere', base: {}, executor: '@fixture/absent:run', installed: [] },
    ])('targets keep their stated inputs where the executor package is $case', async ({ base, executor, installed }, { workspace }) => {
        const graph = await workspace
            .write({ ...provider, ...base })
            .install(...installed.map((at) => pathToFileURL(resolve(workspace.root, at)).href))
            .graph(executing(executor));

        expect(['check', 'check--runner', 'nx-release-publish'].map((target) => graph.nodes['app']?.data.targets?.[target]?.inputs)).toStrictEqual(Array.from({ length: 3 }, () => ['default', { externalDependencies: [] }]));
    });
});

describe('cache passes', () => {
    it.for(['shared', 'relative'] as const)('keeps cache entries for each Nx context root under a %s data directory, however often another root moves', async (location, { workspace, onTestFinished }) => {
        const [first, second] = [join(workspace.root, 'first'), join(workspace.root, 'second')];
        workspace.write({ 'first/nx.json': '{}', 'first/read.txt': 'first', 'second/nx.json': '{}', 'second/read.txt': 'second' });
        const directory = 'tmp/project-graph-cache';
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', location === 'shared' ? join(workspace.root, directory) : directory);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const [, read] = reading(['tool.lock']).createNodes;
        const inWorkspace = (workspaceRoot: string) => read(['tool.lock'], {}, { workspaceRoot, nxJsonConfiguration: {} });

        const initial = await inWorkspace(first);
        const other = await inWorkspace(second);
        workspace.write({ 'first/read.txt': 'edited', 'second/read.txt': 'edited' });
        const warm = await inWorkspace(first);
        workspace.write({ 'first/installed.json': '1' });
        const moved = await inWorkspace(first);
        workspace.write({ 'first/installed.json': '2' });
        await inWorkspace(first);
        const kept = await inWorkspace(second);

        expect([initial, other, warm, moved, kept].map((rows) => rows[0]?.[1].projects?.['lib']?.metadata?.description)).toStrictEqual(['first', 'second', 'first', 'edited', 'second']);
        expect([workspace.root, first, second].map((root) => existsSync(join(root, directory, 'test-nx.hash')))).toStrictEqual(location === 'shared' ? [true, false, false] : [false, true, true]);
    });

    it.for([
        { edited: { 'tools/deep/index.ts': 'export const deep = 2;\n' }, rereads: false },
        { edited: { 'pnpm-lock.yaml': 'lockfileVersion: 9.1\n' }, rereads: false },
        { edited: { 'tools/shared/index.ts': 'export const shared = 2;\n' }, rereads: true },
        { edited: { 'plugin/unread.ts': 'export const unread = 2;\n' }, rereads: false },
        { edited: { 'plugin/index.ts': "export { nested } from './nested/index.ts';\nexport const plugin = 2;\n" }, rereads: true },
        { edited: { 'plugin/nested/index.ts': 'export const nested = 2;\n' }, rereads: true },
        { edited: { 'plugin/worker.ts': 'export const worker = 2;\n' }, rereads: true },
    ])('reads an entry holding tools/shared/index.ts and keyed by the modules plugin/index.ts reaches anew ($rereads) after writing $edited', async ({ edited, rereads }, { workspace }) => {
        const modules = { 'plugin/index.ts': "export { nested } from './nested/index.ts';\n", 'plugin/nested/index.ts': "export const nested = require.resolve('../worker.ts');\n", 'plugin/worker.ts': 'export const worker = 1;\n' };
        workspace.write({ ...provider, ...modules, 'plugin/unread.ts': 'export const unread = 1;\n', 'pnpm-lock.yaml': 'lockfileVersion: 9.0\n', 'tool.lock': 'first\n', 'read.txt': 'first', 'lib/index.ts': '' });
        Record.keys(modules).forEach((file) => {
            utimesSync(join(workspace.root, file), 0, 0);
        });
        const plugin = reading(['tools/shared/index.ts'], pathToFileURL(join(workspace.root, 'plugin/index.ts')).href);
        await workspace.graph(plugin);
        const kept = await workspace.write({ 'read.txt': 'second' }).graph(plugin);

        const graph = await workspace.write(edited).graph(plugin);

        expect([kept.nodes['lib']?.data.metadata?.description, graph.nodes['lib']?.data.metadata?.description]).toStrictEqual(['first', rereads ? 'second' : 'first']);
    });
});

describe('inferred projects', () => {
    it.for(AGGREGATES)('keeps standalone %s targets reachable without creating or joining an aggregate', async (verb, { workspace }) => {
        const hosted = { [`${verb}--host`]: { command: 'false', metadata: { standalone: true } } };
        const host = await workspace.write(provider).graph(stating(hosted));
        const mixed = await workspace.graph(stating({ ...hosted, [`${verb}--ordinary`]: { command: 'true' } }));

        expect(workspace.context(host, 'app', verb).taskGraph).toBeUndefined();
        expect(workspace.context(host, 'app', `${verb}--host`).taskGraph?.roots).toStrictEqual([`app:${verb}--host`]);
        expect(workspace.context(mixed, 'app', verb).taskGraph?.roots).toStrictEqual([`app:${verb}--ordinary`]);
    });

    it('plans ordinary tests, benchmarks and linked inputs across plugin scopes without a standalone task or input', async ({ workspace }) => {
        const scopes = ['first', 'host', 'second'];
        const modules = Record.fromIterableWith(scopes, scopedPlugin);
        workspace.install(import.meta.resolve('nx/package.json')).write({
            ...provider,
            ...modules,
            ...Record.fromIterableWith(scopes, (scope) => [linked(scope), scope]),
            'nx.json': JSON.stringify({ plugins: Record.keys(modules) }),
        });

        const nx = fileURLToPath(import.meta.resolve('nx/bin/nx'));
        const json = execFileSync(...workspace.spawned(execPath, [nx, 'run-many', '-t', AGGREGATES.join(','), '--projects=app', '--graph=stdout'], { encoding: 'utf-8' }, { NX_ISOLATE_PLUGINS: 'false' }));

        const { graph, tasks } = parseJson<GraphJson>(json);

        expect(Record.keys(tasks?.tasks ?? {}).toSorted()).toStrictEqual(['app:bench', 'app:bench--first', 'app:bench--second', 'app:test', 'app:test--first', 'app:test--second']);

        const inputs = await Promise.all(AGGREGATES.map((verb) => workspace.planned(graph, 'app', verb)));

        expect(inputs.map(({ files }) => linkedFiles(files))).toStrictEqual([
            ['linked/first.txt', 'linked/second.txt'],
            ['linked/first.txt', 'linked/second.txt'],
        ]);
    });

    it('keeps the projects of every other file beside each file it refuses or whose manifest Nx cannot read, under the root and named inputs of its Nx context', async ({ workspace }) => {
        workspace.write({ 'nested/broken/project.json': '{', 'lib/project.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }', 'nested/nx.json': '{}', 'nested/lib/project.json': '{ "namedInputs": { "production": ["{projectRoot}/src/**"] } }' });

        const failure = await Promise.resolve(refusing[1](['lib/project.json', 'broken/project.json', 'refused/project.json'], {}, { workspaceRoot: join(workspace.root, 'nested'), nxJsonConfiguration: {} })).catch((error: unknown) => error);

        expect(failure).toMatchObject({ errors: ['broken', 'refused'].map((at) => [`${at}/project.json`, { message: expect.stringContaining(join(at, 'project.json')) as unknown }]), partialResults: [['lib/project.json', { projects: { lib: { metadata: { description: 'production' } } } }]] });
    });

    it.for([
        { sourceFile: 'lib/index.ts', type: 'static' },
        { sourceFile: 'lib/ignored.ts', type: 'implicit' },
        { sourceFile: 'app/index.ts', type: 'implicit' },
    ])('links a project by its edge from $sourceFile as Nx accepts it: $type', async ({ sourceFile, type }, { workspace }) => {
        const graph = await workspace.write({ '.gitignore': 'ignored.ts\n', 'app/project.json': '{ "name": "app" }', 'app/index.ts': '', 'lib/project.json': '{ "name": "lib" }', 'lib/index.ts': '', 'lib/ignored.ts': '' }).graph(linking(sourceFile));

        expect(graph.dependencies['lib']).toStrictEqual([{ source: 'lib', target: 'app', type }]);
    });

    it("gives each verb one target running its tool targets with the run's parameters forwarded and hashing what Nx hashes for each", async ({ workspace }) => {
        const targets = await inferred(stating({ 'check--tsc': { command: 'tsc', inputs: ['production', { externalDependencies: ['typescript'] }] }, 'check--oxlint': { command: 'oxlint' }, 'build--tsc': { command: 'tsc', inputs: [{ dependentTasksOutputFiles: '**/*.d.ts' }] } }), workspace.write(provider).root);

        expect([targets['check'], targets['build']]).toStrictEqual([
            { dependsOn: [{ target: 'check--*', params: 'forward' }], inputs: ['...', 'production', { externalDependencies: ['typescript'] }, 'default', '^default'] },
            { dependsOn: [{ target: 'build--*', params: 'forward' }], inputs: ['...', { dependentTasksOutputFiles: '**/*.d.ts', transitive: true }, { externalDependencies: [] }] },
        ]);
    });

    it('gives a project whose targets declare outputs one clean target naming each of them, under the technology where their tools differ', async ({ workspace }) => {
        const targets = await inferred(stating({ 'build--tsc': { command: 'tsc', outputs: ['{projectRoot}/dist'] }, 'build--vite': { command: 'vite' }, 'test--vitest': { command: 'vitest', outputs: [] }, 'pack--npm': { command: 'npm', outputs: ['{projectRoot}/*.tgz'] } }), workspace.write(provider).root);

        expect(targets['clean--fixture']?.options).toStrictEqual({ targets: ['build--tsc', 'pack--npm'] });
    });
});
