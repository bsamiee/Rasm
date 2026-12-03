import { existsSync, readFileSync, utimesSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import type { CreateNodes } from '@nx/devkit';
import { aggregated, anchored, caching, EXECUTORS, inferring, inferringFiles, namedInput, Root } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { it } from '@rasm/testing/nx';
import { Effect, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

const executing = (executor: string): { readonly createNodes: CreateNodes } => ({
    createNodes: [
        'app/package.json',
        (matched, _, context) =>
            matched.map((file) => [
                file,
                {
                    projects: {
                        app: {
                            root: 'app',
                            targets: aggregated({ check: { runner: { executor, inputs: ['default'] }, shell: { executor: 'nx:run-commands', options: { command: 'true' }, inputs: ['default'] } } }, {}, 'fixture', anchored(context.workspaceRoot), { 'nx-release-publish': { executor, inputs: ['default'] } }),
                        },
                    },
                },
            ]),
    ],
});

const reading = (sources: readonly string[], modules: readonly string[]): { readonly createNodes: CreateNodes } => ({
    createNodes: [
        'tool.lock',
        inferring(Schema.Struct({}), run, function* (files, _, { workspaceRoot }) {
            const pass = yield* caching<{ readonly sources: readonly string[]; readonly read: string }>({ name: 'suite.hash', modules: modules.map((at) => pathToFileURL(join(workspaceRoot, at)).href) });
            const { read } = yield* pass.recall(
                'tool.lock',
                Effect.sync(() => ({ sources, read: readFileSync(join(workspaceRoot, 'read.txt'), 'utf-8') })),
            );
            return files.map((file) => [file, { projects: { lib: { root: 'lib', name: 'lib', metadata: { description: read } } } }] as const);
        }),
    ],
});

const withContext = inferringFiles(Schema.Struct({}), run, { name: 'context.hash', modules: [] }, Effect.succeed, (_file, _pass, _options, context) => Effect.map(Root, (root) => ({ projects: { lib: { root: 'lib', metadata: { inferenceRoot: root, namedInput: namedInput('lib', context) } } } })));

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
        { case: 'installed from outside the workspace', base: {}, executor: EXECUTORS.clean, installed: [fileURLToPath(import.meta.resolve('@rasm/nx/package.json'))] },
        { case: 'installed in node_modules with a project.json', base: { 'node_modules/@fixture/runner/package.json': '{ "name": "@fixture/runner" }', 'node_modules/@fixture/runner/project.json': '{}' }, executor: '@fixture/runner:run', installed: [] },
        { case: 'held by no workspace member', base: { 'package.json': '{ "name": "repo", "private": true, "workspaces": ["app"] }' }, executor: '@fixture/runner:run', installed: ['tools/runner/package.json'] },
        { case: 'resolving nowhere', base: {}, executor: '@fixture/absent:run', installed: [] },
    ])('targets keep their stated inputs where the executor package is $case', async ({ base, executor, installed }, { workspace }) => {
        const graph = await workspace
            .write({ ...provider, ...base })
            .install(...installed.map((at) => pathToFileURL(resolve(workspace.root, at)).href))
            .graph(executing(executor));

        expect(['check', 'check--runner', 'nx-release-publish'].map((target) => graph.nodes['app']?.data.targets?.[target]?.inputs)).toStrictEqual([['default'], ['default'], ['default']]);
    });
});

describe('cache passes', () => {
    it.for(['shared', 'relative'] as const)('keeps cache entries for each Nx context root under a %s data directory', async (location, { workspace, onTestFinished }) => {
        const [first, second] = [join(workspace.root, 'first'), join(workspace.root, 'second')];
        workspace.write({ 'first/nx.json': '{}', 'first/read.txt': 'first', 'second/nx.json': '{}', 'second/read.txt': 'second' });
        const directory = 'tmp/project-graph-cache';
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', location === 'shared' ? join(workspace.root, directory) : directory);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const [, read] = reading([], []).createNodes;
        const inWorkspace = (workspaceRoot: string) => read(['tool.lock'], {}, { workspaceRoot, nxJsonConfiguration: {} });

        const initial = await inWorkspace(first);
        const other = await inWorkspace(second);
        workspace.write({ 'first/read.txt': 'edited' });
        const warm = await inWorkspace(first);

        expect([initial, other, warm].map((rows) => rows[0]?.[1].projects?.['lib']?.metadata?.description)).toStrictEqual(['first', 'second', 'first']);
        expect([workspace.root, first, second].map((root) => existsSync(join(root, directory, 'suite.hash')))).toStrictEqual(location === 'shared' ? [true, false, false] : [false, true, true]);
    });

    it.for([
        { sources: [], modules: [], edited: { 'tools/deep/index.ts': 'export const deep = 2;\n' }, rereads: false },
        { sources: [], modules: [], edited: { 'pnpm-lock.yaml': 'lockfileVersion: 9.1\n' }, rereads: false },
        { sources: ['tools/shared/index.ts'], modules: [], edited: { 'tools/deep/index.ts': 'export const deep = 2;\n' }, rereads: false },
        { sources: ['tools/shared/index.ts'], modules: [], edited: { 'tools/shared/index.ts': 'export const shared = 2;\n' }, rereads: true },
        { sources: [], modules: ['plugin/index.ts'], edited: { 'plugin/nested/index.ts': 'export const nested = 1;\n' }, rereads: false },
        { sources: [], modules: ['plugin/index.ts'], edited: { 'plugin/index.ts': 'export const plugin = 2;\n' }, rereads: true },
    ])('reads an entry holding $sources and keyed by $modules anew ($rereads) after writing $edited', async ({ sources, modules, edited, rereads }, { workspace }) => {
        workspace.write({ ...provider, 'pnpm-lock.yaml': 'lockfileVersion: 9.0\n', 'tool.lock': 'first\n', 'read.txt': 'first', 'lib/index.ts': '', 'plugin/index.ts': 'export const plugin = 1;\n' });
        utimesSync(join(workspace.root, 'plugin/index.ts'), 0, 0);
        await workspace.graph(reading(sources, modules));
        const kept = await workspace.write({ 'read.txt': 'second' }).graph(reading(sources, modules));

        const graph = await workspace.write(edited).graph(reading(sources, modules));

        expect([kept.nodes['lib']?.data.metadata?.description, graph.nodes['lib']?.data.metadata?.description]).toStrictEqual(['first', rereads ? 'second' : 'first']);
    });
});

describe('inference context', () => {
    it('supplies Nx’s root and locally named inputs to each matched file', async ({ workspace }) => {
        workspace.write({
            'lib/project.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
            'nested/nx.json': '{}',
            'nested/lib/project.json': '{ "namedInputs": { "production": ["{projectRoot}/src/**"] } }',
        });
        const workspaceRoot = join(workspace.root, 'nested');
        const rows = await withContext(['lib/project.json'], {}, { workspaceRoot, nxJsonConfiguration: {} });

        expect(rows[0]?.[1].projects?.['lib']?.metadata).toStrictEqual({ inferenceRoot: workspaceRoot, namedInput: 'production' });
    });
});

describe('aggregate targets', () => {
    it("gives each verb one target running its tool targets with the run's parameters forwarded and hashing what Nx hashes for each, the inputs a manifest states included", () => {
        const targets = aggregated(
            { check: { tsc: { inputs: ['production', { externalDependencies: ['typescript'] }] }, eslint: {} }, build: { tsc: { inputs: ['default', { dependentTasksOutputFiles: '**/*.d.ts' }] } } },
            { 'check--tsc': { inputs: ['production', '{workspaceRoot}/tsconfig.base.json'] }, 'check--custom': { inputs: ['{projectRoot}/custom/**'] } },
            'typescript',
            anchored(import.meta.dirname),
        );

        expect([targets['check'], targets['build']]).toStrictEqual([
            { dependsOn: [{ target: 'check--*', params: 'forward' }], inputs: ['...', 'production', '{workspaceRoot}/tsconfig.base.json', 'default', '^default', '{projectRoot}/custom/**'] },
            { dependsOn: [{ target: 'build--*', params: 'forward' }], inputs: ['...', 'default', { dependentTasksOutputFiles: '**/*.d.ts', transitive: true }] },
        ]);
    });
});

describe('clean targets', () => {
    it('derives one clean target naming each target whose tool declares outputs, by verb then tool, under the technology where tools differ', () => {
        const targets = aggregated({ build: { tsc: { outputs: ['{projectRoot}/dist'] }, vite: {} }, test: { vitest: { outputs: [] } }, pack: { npm: { outputs: ['{projectRoot}/*.tgz'] } } }, {}, 'typescript', anchored(import.meta.dirname));

        expect(targets['clean--typescript']?.options).toStrictEqual({ targets: ['build--tsc', 'pack--npm'] });
    });
});
