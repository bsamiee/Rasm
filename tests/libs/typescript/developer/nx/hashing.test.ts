import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, statSync, utimesSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { DependencyType, parseJson, type TargetConfiguration } from '@nx/devkit';
import manifest from '@rasm/nx/package.json' with { type: 'json' };
import { createPlugin } from '@rasm/nx/plugin';
import { it } from '@rasm/testing/nx';
import { Cause, Effect, Record, Schema } from 'effect';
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
    createPlugin({
        name: 'fixture',
        module: import.meta.url,
        glob: 'app/package.json',
        technology: 'fixture',
        nodes: () => ({
            projects: { app: { targets: { ...targets } } },
        }),
    });

const executing = (executor: string) =>
    stating({
        'check--runner': { executor, inputs: ['default'] },
        'check--shell': { executor: 'nx:run-commands', options: { command: 'true' }, inputs: ['default'] },
        'nx-release-publish': { executor, inputs: ['default'] },
    });

const reading = (sources: readonly string[], module = import.meta.url, environment: readonly string[] = []) =>
    createPlugin({
        name: 'test-nx',
        module,
        glob: 'tool.lock',
        nodes: (_file, _options, { workspaceRoot }) => ({
            sources,
            installed: [join(workspaceRoot, 'installed.json')],
            environment,
            projects: { lib: { name: 'lib', metadata: { description: readFileSync(join(workspaceRoot, 'read.txt'), 'utf-8') } } },
        }),
    });

const inferred = async ({ createNodes }: ReturnType<typeof stating>, workspaceRoot: string) => {
    const nodes = createNodes?.[1];
    const [[, { projects }] = ['', {}]] = nodes === undefined ? [] : await nodes(['app/package.json'], {}, { workspaceRoot, nxJsonConfiguration: {} });
    return projects?.['app']?.targets ?? {};
};

const linking = (sourceFile: string) =>
    createPlugin({
        name: 'linker',
        module: import.meta.url,
        glob: '**/project.json',
        dependencies: true,
        nodes: (file) => ({
            projects: { [dirname(file)]: {} },
            edges: [{ source: 'lib', target: 'app', type: DependencyType.static, sourceFile }],
        }),
    });

const refusing = createPlugin({
    name: 'refuser',
    module: import.meta.url,
    glob: '**/project.json',
    nodes: (file, _options, context) => (file.startsWith('refused/') ? Effect.fail(new Cause.NoSuchElementError(file)) : { projects: { [dirname(file)]: { metadata: { description: context.input(dirname(file)) } } } }),
});

const linked = (scope: string) => `${LINKED_ROOT}/${scope}.txt`;

const linkedFiles = (files: readonly string[]) => files.filter((file) => file.startsWith(`${LINKED_ROOT}/`)).toSorted();

const scopedPlugin = (scope: string) => {
    const targets = Record.fromIterableWith(AGGREGATES, (verb) => [`${verb}--${scope}`, { command: 'node --version', inputs: [`{workspaceRoot}/${linked(scope)}`], metadata: { standalone: scope === 'host' } }]);
    return [
        `./${scope}.mjs`,
        `import { createPlugin } from ${JSON.stringify(import.meta.resolve('@rasm/nx/plugin'))};
export const { name, createNodes } = createPlugin({
    name: ${JSON.stringify(`fixture-${scope}`)},
    module: import.meta.url,
    glob: 'app/package.json',
    nodes: () => ({ projects: { app: { targets: ${JSON.stringify(targets)} } } }),
});\n`,
    ] as const;
};

const mergedPluginSource = (pluginName: string, command: string, cachePattern: string, checkWord: string) =>
    `import { createPlugin } from ${JSON.stringify(import.meta.resolve('@rasm/nx/plugin'))};
export const { name, createNodes } = createPlugin({
    name: ${JSON.stringify(pluginName)},
    module: import.meta.url,
    glob: 'app/package.json',
    nodes: () => ({
        projects: {
            app: {
                clean: { commands: [['echo', ${JSON.stringify(command)}]], cachePatterns: [${JSON.stringify(cachePattern)}] },
                targets: [{ verb: 'check', merge: true, target: { executor: '@rasm/nx:run', options: { commands: [['echo', ${JSON.stringify(checkWord)}]] } } }],
            },
        },
    }),
});\n`;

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
    it.for(['shared', 'relative'] as const)('keeps cache entries for each Nx context root under a %s data directory, skipping disk writes on warm hits', async (location, { workspace, onTestFinished }) => {
        const [first, second] = [join(workspace.root, 'first'), join(workspace.root, 'second')];
        workspace.write({ 'first/nx.json': '{}', 'first/read.txt': 'first', 'first/tool.lock': '1', 'second/nx.json': '{}', 'second/read.txt': 'second', 'second/tool.lock': '1' });
        const directory = 'tmp/project-graph-cache';
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', location === 'shared' ? join(workspace.root, directory) : directory);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const read = reading(['tool.lock']).createNodes?.[1];

        expect(read).toBeDefined();

        const inWorkspace = (workspaceRoot: string) => read?.(['tool.lock'], {}, { workspaceRoot, nxJsonConfiguration: {} }) ?? Promise.resolve([]);

        const initial = await inWorkspace(first);
        const other = await inWorkspace(second);
        const hashFile = join(location === 'shared' ? workspace.root : first, directory, 'test-nx.hash');
        utimesSync(hashFile, 1000, 1000);
        workspace.write({ 'first/read.txt': 'edited', 'second/read.txt': 'edited' });
        const warm = await inWorkspace(first);
        const warmMtime = statSync(hashFile).mtimeMs;
        workspace.write({ 'first/installed.json': '1' });
        const moved = await inWorkspace(first);
        workspace.write({ 'first/installed.json': '2' });
        await inWorkspace(first);
        const kept = await inWorkspace(second);

        expect(warmMtime).toBe(1_000_000);
        expect([initial, other, warm, moved, kept].map((rows) => rows[0]?.[1].projects?.['lib']?.metadata?.description)).toStrictEqual(['first', 'second', 'first', 'edited', 'second']);
        expect([workspace.root, first, second].map((root) => existsSync(join(root, directory, 'test-nx.hash')))).toStrictEqual(location === 'shared' ? [true, false, false] : [false, true, true]);
    });

    it('invalidates cached entries when an exact or prefix-wildcard environment variable changes', async ({ workspace, onTestFinished }) => {
        workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'read.txt': 'first' });
        vi.stubEnv('PLUGIN_MODE', 'dev');
        vi.stubEnv('PLUGIN_EXTRA_A', '1');
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const read = reading(['tool.lock'], import.meta.url, ['PLUGIN_MODE', 'PLUGIN_EXTRA_*']).createNodes?.[1];
        const call = () => read?.(['tool.lock'], {}, { workspaceRoot: workspace.root, nxJsonConfiguration: {} }) ?? Promise.resolve([]);

        const first = await call();
        workspace.write({ 'read.txt': 'second' });
        const warm = await call();
        vi.stubEnv('PLUGIN_EXTRA_B', '2');
        const invalidated = await call();

        expect([first, warm, invalidated].map((rows) => rows[0]?.[1].projects?.['lib']?.metadata?.description)).toStrictEqual(['first', 'first', 'second']);
    });

    it('keeps warm cache hits when a listings-matched file content changes, and invalidates when a matching file is added or removed', async ({ workspace }) => {
        let calls = 0;
        const listed = createPlugin({
            name: 'test-listings',
            module: import.meta.url,
            glob: 'tool.lock',
            nodes: () => {
                calls += 1;
                return {
                    sources: ['tool.lock'],
                    listings: ['specs/*.spec.ts'],
                    projects: { lib: { name: 'lib', metadata: { description: `run:${calls}` } } },
                };
            },
        });
        workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'specs/a.spec.ts': 'export const a = 1;\n' });

        const initial = await workspace.graph(listed);
        const contentEdited = await workspace.write({ 'specs/a.spec.ts': 'export const a = 2;\n' }).graph(listed);
        const fileAdded = await workspace.write({ 'specs/b.spec.ts': 'export const b = 1;\n' }).graph(listed);
        const fileRemoved = await workspace.remove('specs/b.spec.ts').graph(listed);

        expect([initial, contentEdited, fileAdded, fileRemoved].map((graph) => graph.nodes['lib']?.data.metadata?.description)).toStrictEqual(['run:1', 'run:1', 'run:2', 'run:3']);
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
        const modules = {
            'plugin/index.ts': "export { nested } from './nested/index.ts';\n",
            'plugin/nested/index.ts': "export const nested = require.resolve('../worker.ts');\n",
            'plugin/worker.ts': 'export const worker = 1;\n',
        };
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
    it('omits createDependencies, preTasksExecution, and postTasksExecution unless declared', () => {
        const minimal = createPlugin({ name: 'minimal', glob: '**/package.json', nodes: () => undefined });
        const hooked = createPlugin({
            name: 'hooked',
            glob: '**/package.json',
            dependencies: true,
            hooks: { preTasksExecution: () => undefined, postTasksExecution: () => undefined },
            nodes: () => undefined,
        });

        expect(['createDependencies' in minimal, 'preTasksExecution' in minimal, 'postTasksExecution' in minimal]).toStrictEqual([false, false, false]);
        expect(['createDependencies' in hooked, 'preTasksExecution' in hooked, 'postTasksExecution' in hooked]).toStrictEqual([true, true, true]);
    });

    it('emits only the bare release tag when project.release is configured, never technology:* tags, and auto-infers bare attach and merged clean', async ({ workspace }) => {
        const plugin = createPlugin({
            name: 'packaged',
            module: import.meta.url,
            glob: 'app/package.json',
            options: Schema.Struct({
                buildTargetName: Schema.optionalKey(Schema.String),
            }),
            technology: 'rust',
            versionActions: '@fixture/rust/version-actions',
            prepare: (missed) => missed.length,
            nodes: (_file, _options, _context, count) => ({
                projects: {
                    app: {
                        release: {},
                        metadata: { description: `prepared:${count}` },
                        clean: {
                            commands: [['rm', '-rf', 'tmp']],
                            cachePatterns: ['app/*.cache'],
                        },
                        targets: [
                            { verb: 'build', release: true, target: { command: 'echo build', outputs: ['{projectRoot}/dist'] } },
                            { verb: 'check', merge: true, target: { executor: '@rasm/nx:run', options: { commands: [['echo', 'check']] } } },
                        ],
                    },
                },
            }),
        });

        const graph = await workspace.write(provider).graph(plugin, { buildTargetName: 'compile' });
        const app = graph.nodes['app']?.data;

        expect(app?.tags).toStrictEqual(['release', 'npm:private']);
        expect(app).toMatchObject({
            metadata: { technologies: ['rust'], description: 'prepared:1' },
            release: { version: { versionActions: '@fixture/rust/version-actions' } },
            targets: {
                attach: {
                    executor: '@rasm/nx:attach',
                    dependsOn: ['compile'],
                    configurations: { release: {} },
                },
                clean: {
                    executor: '@rasm/nx:clean',
                    options: { commands: [['rm', '-rf', 'tmp']], cachePatterns: ['app/*.cache'] },
                    configurations: { cache: { cache: true } },
                },
                check: {
                    executor: '@rasm/nx:run',
                    options: { commands: [['echo', 'check']] },
                },
            },
        });
    });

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
        workspace.write({
            'nested/broken/project.json': '{',
            'lib/project.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
            'nested/nx.json': '{}',
            'nested/lib/project.json': '{ "namedInputs": { "production": ["{projectRoot}/src/**"] } }',
        });

        const nodes = refusing.createNodes?.[1];
        const failure = await Promise.resolve(nodes?.(['lib/project.json', 'broken/project.json', 'refused/project.json'], {}, { workspaceRoot: join(workspace.root, 'nested'), nxJsonConfiguration: {} })).catch((error: unknown) => error);

        expect(failure).toMatchObject({
            errors: ['broken', 'refused'].map((at) => [`${at}/project.json`, { message: expect.stringContaining(join(at, 'project.json')) as unknown }]),
            partialResults: [['lib/project.json', { projects: { lib: { metadata: { description: 'production' } } } }]],
        });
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
        const targets = await inferred(
            stating({
                'check--tsc': { command: 'tsc', inputs: ['production', { externalDependencies: ['typescript'] }] },
                'check--oxlint': { command: 'oxlint' },
                'build--tsc': { command: 'tsc', inputs: [{ dependentTasksOutputFiles: '**/*.d.ts' }] },
            }),
            workspace.write(provider).root,
        );

        expect([targets['check'], targets['build']]).toStrictEqual([
            { executor: 'nx:noop', dependsOn: [{ target: 'check--*', params: 'forward' }], inputs: ['...', 'production', { externalDependencies: ['typescript'] }, 'default', '^default'] },
            { executor: 'nx:noop', dependsOn: [{ target: 'build--*', params: 'forward' }], inputs: ['...', { dependentTasksOutputFiles: '**/*.d.ts', transitive: true }, { externalDependencies: [] }] },
        ]);
    });

    it('gives a project whose targets declare outputs one merged clean target with no targets list', async ({ workspace }) => {
        const targets = await inferred(
            stating({
                'build--tsc': { command: 'tsc', outputs: ['{projectRoot}/dist'] },
                'build--vite': { command: 'vite' },
                'test--vitest': { command: 'vitest', outputs: [] },
                'pack--npm': { command: 'npm', outputs: ['{projectRoot}/*.tgz'] },
            }),
            workspace.write(provider).root,
        );

        expect(targets['clean']).toMatchObject({ executor: '@rasm/nx:clean' });
        expect(targets['clean']?.options).toBeUndefined();
        expect(targets['clean--fixture']).toBeUndefined();
    });

    it('merges clean (-c cache) and @rasm/nx:run targets across multiple plugins through Nx target-merging', ({ workspace }) => {
        workspace.install(import.meta.resolve('nx/package.json')).write({
            ...provider,
            './alpha.mjs': mergedPluginSource('alpha', 'clean-alpha', 'app/*.a', 'check-alpha'),
            './beta.mjs': mergedPluginSource('beta', 'clean-beta', 'app/*.b', 'check-beta'),
            'nx.json': JSON.stringify({ plugins: ['./alpha.mjs', './beta.mjs'] }),
        });

        const nx = fileURLToPath(import.meta.resolve('nx/bin/nx'));
        const json = execFileSync(...workspace.spawned(execPath, [nx, 'show', 'project', 'app', '--json'], { encoding: 'utf-8' }, { NX_ISOLATE_PLUGINS: 'false' }));
        const project = parseJson<{ readonly targets?: Readonly<Record<string, TargetConfiguration>> }>(json);

        expect(project.targets?.['clean']).toMatchObject({
            executor: '@rasm/nx:clean',
            options: {
                commands: [
                    ['echo', 'clean-alpha'],
                    ['echo', 'clean-beta'],
                ],
                cachePatterns: ['app/*.a', 'app/*.b'],
            },
            configurations: { cache: { cache: true } },
        });
        expect(project.targets?.['check']).toMatchObject({
            executor: '@rasm/nx:run',
            options: {
                commands: [
                    ['echo', 'check-alpha'],
                    ['echo', 'check-beta'],
                ],
            },
        });
    });

    it('derives plugin name and versionActions from module metadata and exposes workspace path, manifest, output, and unregistered helpers on PluginContext', async ({ workspace }) => {
        const plugin = createPlugin({
            module: import.meta.url,
            glob: '**/marker.txt',
            versionActions: true,
            options: Schema.Struct({
                buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
                checkLintTargetName: Schema.optionalKey(Schema.NonEmptyString),
            }),
            nodes: (file, _options, context) => {
                const root = dirname(file);
                if (!context.isProject(root)) {
                    return context.unregistered(root);
                }
                const manifestData = context.readJson(`${root}/package.json`, Schema.Struct({ name: Schema.String }));
                return {
                    projects: {
                        [root]: {
                            release: {},
                            metadata: {
                                description: JSON.stringify({
                                    pluginName: context.pluginName,
                                    ownExec: context.executor('serve'),
                                    nxExec: context.nxExecutor('run'),
                                    buildTarget: context.targetName('build'),
                                    lintTarget: context.targetName('check', 'lint'),
                                    contained: [context.isContained('a/b'), context.isContained('..'), context.isContained('/abs')],
                                    ancestors: context.ancestors('a/b/c'),
                                    projectName: context.readProjectName(root),
                                    manifestPresent: manifestData._tag === 'Some',
                                    output: context.resolveOutput('/{workspaceRoot}/.artifacts/out/{projectName}/', root),
                                    rootOutput: context.resolveOutput('/', root),
                                }),
                            },
                        },
                    },
                };
            },
        });

        workspace.write({
            'package.json': '{ "name": "repo", "private": true, "workspaces": ["apps/*"] }',
            'apps/web/package.json': '{ "name": "@scope/web", "nx": { "name": "web-app" } }',
            'apps/web/marker.txt': '',
            'loose/marker.txt': '',
        });

        const nodes = plugin.createNodes?.[1];
        const results = (await nodes?.(['apps/web/marker.txt', 'loose/marker.txt'], { buildTargetName: 'compile' }, { workspaceRoot: workspace.root, nxJsonConfiguration: {} })) ?? [];
        const web = results.find(([file]) => file === 'apps/web/marker.txt')?.[1].projects?.['apps/web'];
        const loose = results.find(([file]) => file === 'loose/marker.txt')?.[1];

        expect(plugin.name).toBe('@rasm/test-nx');
        expect(web?.release).toStrictEqual({ version: { versionActions: '@rasm/test-nx/version-actions' } });
        expect(JSON.parse(web?.metadata?.description ?? '{}')).toStrictEqual({
            pluginName: '@rasm/test-nx',
            ownExec: '@rasm/test-nx:serve',
            nxExec: '@rasm/nx:run',
            buildTarget: 'compile',
            lintTarget: 'check--lint',
            contained: [true, false, false],
            ancestors: ['a/b', 'a', '.'],
            projectName: 'web-app',
            manifestPresent: true,
            output: '.artifacts/out/web-app',
            rootOutput: '.',
        });
        expect(loose).toStrictEqual({});
    });

    it('re-evaluates workspace matchers when root workspaces change, normalizes roots in readProjectName/resolveOutput/ancestors, and tolerates empty or null sibling name fields', async ({ workspace }) => {
        const plugin = createPlugin({
            name: 'test-unregistered-refresh',
            module: import.meta.url,
            glob: '**/marker.txt',
            nodes: (file, _options, context) => {
                const root = dirname(file);
                if (!context.isProject(root)) {
                    return context.unregistered(root);
                }
                return {
                    sources: [file],
                    projects: {
                        [root]: {
                            name: context.readProjectName(`./${root}/`),
                            metadata: {
                                description: JSON.stringify({
                                    rootName: context.readProjectName(''),
                                    projectOutput: context.resolveOutput('{projectRoot}/dist', ''),
                                    leadingOutput: context.resolveOutput('/.artifacts/out', root),
                                    winAncestors: context.ancestors('a\\b\\c\\'),
                                }),
                            },
                        },
                    },
                };
            },
        });
        workspace.write({
            'nx.json': '{}',
            'package.json': '{ "name": "repo", "private": true, "workspaces": ["apps/*"] }',
            'loose/package.json': '{ "name": "", "nx": { "name": "promoted-loose" } }',
            'loose/marker.txt': '',
        });

        const before = await workspace.graph(plugin);
        const after = await workspace.write({ 'package.json': '{ "name": "repo", "private": true, "workspaces": ["apps/*", "loose"] }' }).graph(plugin);

        expect(before.nodes['promoted-loose']).toBeUndefined();
        expect(JSON.parse(after.nodes['promoted-loose']?.data.metadata?.description ?? '{}')).toStrictEqual({
            rootName: 'repo',
            projectOutput: 'dist',
            leadingOutput: '.artifacts/out',
            winAncestors: ['a/b', 'a', '.'],
        });
    });
});
