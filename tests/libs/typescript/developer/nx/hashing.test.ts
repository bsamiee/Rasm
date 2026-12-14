import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, statSync, utimesSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { DependencyType, type GraphJson, parseJson, type TargetConfiguration } from '@nx/devkit';
import manifest from '@rasm/nx/package.json' with { type: 'json' };
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Cause, Effect, Formatter, MutableRef, Option, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const AGGREGATES = ['test', 'bench'];
const SCOPES = ['first', 'second'];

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
    Plugin({
        name: 'fixture',
        module: import.meta.url,
        glob: 'app/package.json',
        technology: 'fixture',
        options: Schema.Struct({}),
        nodes: () => () => ({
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
    Plugin({
        name: 'test-nx',
        module,
        glob: 'tool.lock',
        options: Schema.Struct({}),
        nodes:
            (_missed, { workspaceRoot }) =>
            () => ({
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

const refusing = Plugin({
    name: 'refuser',
    module: import.meta.url,
    glob: '**/project.json',
    options: Schema.Struct({}),
    nodes: (_missed, context) => (file) => (file.startsWith('refused/') ? Effect.fail(new Cause.NoSuchElementError(file)) : { projects: { [dirname(file)]: { metadata: { description: context.input(dirname(file)) } } } }),
});

const linked = (scope: string) => `linked/${scope}.txt`;

const pluginSource = (pluginName: string, app: object) =>
    `import { Plugin } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/plugin'))};
import { Schema } from ${Formatter.formatJson(import.meta.resolve('effect'))};
export const { name, createNodes } = Plugin({
    name: ${Formatter.formatJson(pluginName)},
    module: import.meta.url,
    glob: 'app/package.json',
    options: Schema.Struct({}),
    nodes: () => () => ({ projects: { app: ${Formatter.formatJson(app)} } }),
});\n`;

const mergedPluginSource = (pluginName: string) =>
    pluginSource(pluginName, {
        clean: { commands: [['echo', `clean-${pluginName}`]], cachePatterns: [`app/*.${pluginName}`] },
        targets: [{ verb: 'check', merge: true, target: { executor: '@rasm/nx:run', options: { commands: [['echo', `check-${pluginName}`]] } } }],
    });

const scopedPlugins = Record.fromIterableWith(SCOPES, (scope) => [`./${scope}.mjs`, pluginSource(`fixture-${scope}`, { targets: Record.fromIterableWith(AGGREGATES, (verb) => [`${verb}--${scope}`, { command: 'node --version', inputs: [`{workspaceRoot}/${linked(scope)}`] }]) })] as const);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('executor inputs', () => {
    it.for(['check--runner', 'check', 'nx-release-publish'])('app:%s hashes the modules its executor loads from every workspace package, and no other file of them', async (target, { workspace }) => {
        const graph = await workspace
            .write(provider)
            .install(...['runner', 'shared', 'deep'].map((tool) => pathToFileURL(join(workspace.root, 'tools', tool, 'package.json')).href))
            .graph(executing('@fixture/runner:run'));

        const { files } = await workspace.planned({ graph, project: 'app', target }, true);

        expect(files.filter((file) => file.startsWith('tools/')).toSorted()).toStrictEqual(['tools/deep/index.ts', 'tools/runner/executors/run/executor.ts', 'tools/runner/executors/run/schema.json', 'tools/runner/executors/run/script.py', 'tools/runner/late.ts', 'tools/shared/index.ts']);
    });

    it('target of another executor hashes none of them', async ({ workspace }) => {
        const graph = await workspace
            .write(provider)
            .install(pathToFileURL(join(workspace.root, 'tools/runner/package.json')).href)
            .graph(executing('@fixture/runner:run'));

        const { files } = await workspace.planned({ graph, project: 'app', target: 'check--shell' }, true);

        expect(files.filter((file) => file.startsWith('tools/'))).toStrictEqual([]);
    });

    it.for([
        { case: 'installed from outside the workspace', base: {}, executor: `${manifest.name}:clean`, installed: [fileURLToPath(import.meta.resolve('@rasm/nx/package.json'))], externalDependencies: [manifest.name] },
        { case: 'installed in node_modules with a project.json', base: { 'node_modules/@fixture/runner/package.json': '{ "name": "@fixture/runner", "version": "1.0.0" }', 'node_modules/@fixture/runner/project.json': '{}' }, executor: '@fixture/runner:run', installed: [], externalDependencies: ['@fixture/runner'] },
        { case: 'held by no workspace member', base: { 'package.json': '{ "name": "repo", "private": true, "workspaces": ["app"] }' }, executor: '@fixture/runner:run', installed: ['tools/runner/package.json'] },
        { case: 'available in the host process but absent from the workspace', base: {}, executor: `${manifest.name}:clean`, installed: [] },
    ])('targets keep their stated inputs and hash a versioned executor package $case', async ({ base, executor, installed, externalDependencies = [] }, { workspace }) => {
        const graph = await workspace
            .write({ ...provider, ...base })
            .install(...installed.map((at) => pathToFileURL(resolve(workspace.root, at)).href))
            .graph(executing(executor));

        const inputs = ['default', { externalDependencies }];

        expect(graph.nodes['app']?.data.targets).toMatchObject({ check: { inputs }, 'check--runner': { inputs }, 'nx-release-publish': { inputs } });
    });
});

describe('cache passes', () => {
    it.for([
        { location: 'shared', directory: (root: string) => join(root, 'tmp/project-graph-cache'), written: [true, false, false] },
        { location: 'relative', directory: () => 'tmp/project-graph-cache', written: [false, true, true] },
    ])('keeps cache entries for each Nx context root under a $location data directory, skipping disk writes on warm hits', async ({ directory, written }, { workspace }) => {
        const first = join(workspace.root, 'first');
        const second = join(workspace.root, 'second');
        workspace.write({ 'first/nx.json': '{}', 'first/read.txt': 'first', 'first/tool.lock': '1', 'second/nx.json': '{}', 'second/read.txt': 'second', 'second/tool.lock': '1' });
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', directory(workspace.root));
        const read = reading(['tool.lock']).createNodes?.[1];

        expect(read).toBeDefined();

        const inWorkspace = (workspaceRoot: string) => read?.(['tool.lock'], {}, { workspaceRoot, nxJsonConfiguration: {} }) ?? Promise.resolve([]);

        const initial = await inWorkspace(first);
        const other = await inWorkspace(second);
        const hashFile = resolve(first, directory(workspace.root), 'test-nx.hash');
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
        expect([workspace.root, first, second].map((root) => existsSync(join(root, 'tmp/project-graph-cache/test-nx.hash')))).toStrictEqual(written);
    });

    it('invalidates cached entries when an exact or prefix-wildcard environment variable changes', async ({ workspace }) => {
        workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'read.txt': 'first' });
        vi.stubEnv('PLUGIN_MODE', 'dev');
        vi.stubEnv('PLUGIN_EXTRA_A', '1');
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
        const calls = MutableRef.make(0);
        const listed = Plugin({
            name: 'test-listings',
            module: import.meta.url,
            glob: 'tool.lock',
            options: Schema.Struct({}),
            nodes: () => () => ({
                sources: ['tool.lock'],
                listings: ['specs/*.spec.ts'],
                projects: { lib: { name: 'lib', metadata: { description: `run:${MutableRef.incrementAndGet(calls)}` } } },
            }),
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
        const minimal = Plugin({ name: 'minimal', glob: '**/package.json', options: Schema.Struct({}), nodes: () => () => undefined });
        const hooked = Plugin({
            name: 'hooked',
            glob: '**/package.json',
            dependencies: true,
            hooks: { preTasksExecution: () => undefined, postTasksExecution: () => undefined },
            options: Schema.Struct({}),
            nodes: () => () => undefined,
        });

        expect(['createDependencies' in minimal, 'preTasksExecution' in minimal, 'postTasksExecution' in minimal]).toStrictEqual([false, false, false]);
        expect(['createDependencies' in hooked, 'preTasksExecution' in hooked, 'postTasksExecution' in hooked]).toStrictEqual([true, true, true]);
    });

    it('emits only the bare release tag when project.release is configured, never technology:* tags, and auto-infers bare attach and merged clean', async ({ workspace }) => {
        const plugin = Plugin({
            name: 'packaged',
            module: import.meta.url,
            glob: 'app/package.json',
            options: Schema.Struct({
                buildTargetName: Schema.optionalKey(Schema.String),
            }),
            technology: 'rust',
            versionActions: '@fixture/rust/version-actions',
            nodes: (missed) => () => ({
                projects: {
                    app: {
                        release: {},
                        metadata: { description: `prepared:${missed.length}` },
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

    it('selects tests and benchmarks through a changed tool input and runs every contributing plugin', ({ workspace }) => {
        workspace.install(import.meta.resolve('nx/package.json')).write({
            ...provider,
            ...scopedPlugins,
            ...Record.fromIterableWith(SCOPES, (scope) => [linked(scope), scope]),
            'nx.json': Formatter.formatJson({ plugins: Record.keys(scopedPlugins) }),
        });

        const nx = fileURLToPath(import.meta.resolve('nx/bin/nx'));
        const json = execFileSync(...workspace.spawned(execPath, [nx, 'affected', '-t', AGGREGATES.join(','), `--files=${linked('first')}`, '--graph=stdout'], { encoding: 'utf-8', env: { NX_ISOLATE_PLUGINS: 'false' } }));

        const { tasks } = parseJson<GraphJson>(json);

        expect(Record.keys(tasks?.tasks ?? {}).toSorted()).toStrictEqual(['app:bench', 'app:bench--first', 'app:bench--second', 'app:test', 'app:test--first', 'app:test--second']);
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
            errors: ['broken', 'refused'].map((at): readonly [string, { readonly message: unknown }] => [`${at}/project.json`, { message: expect.stringContaining(join(at, 'project.json')) }]),
            partialResults: [['lib/project.json', { projects: { lib: { metadata: { description: 'production' } } } }]],
        });
    });

    it.for([
        { sourceFile: 'lib/index.ts', type: DependencyType.static },
        { sourceFile: 'lib/ignored.ts', type: DependencyType.implicit },
        { sourceFile: 'app/index.ts', type: DependencyType.implicit },
    ])('links a project by its edge from $sourceFile as Nx accepts it: $type', async ({ sourceFile, type }, { workspace }) => {
        const graph = await workspace.write({ '.gitignore': 'ignored.ts\n', 'app/project.json': '{ "name": "app" }', 'app/index.ts': '', 'lib/project.json': '{ "name": "lib" }', 'lib/index.ts': '', 'lib/ignored.ts': '' }).graph(
            Plugin({
                name: 'linker',
                module: import.meta.url,
                glob: '**/project.json',
                dependencies: true,
                options: Schema.Struct({}),
                nodes: () => (file) => ({
                    projects: { [dirname(file)]: {} },
                    edges: [{ source: 'lib', target: 'app', type: DependencyType.static, sourceFile }],
                }),
            }),
        );

        expect(graph.dependencies['lib']).toStrictEqual([{ source: 'lib', target: 'app', type }]);
    });

    it('forwards CLI arguments to checkers and keeps them out of compiler invocations', async ({ workspace }) => {
        const targets = await inferred(stating({ 'check--tsc': { command: 'tsc' }, 'build--tsc': { command: 'tsc' } }), workspace.write(provider).root);

        expect(targets['check']?.dependsOn).toStrictEqual([{ target: 'check--*', params: 'forward' }]);
        expect(targets['build']?.dependsOn).toStrictEqual([{ target: 'build--*' }]);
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
            './alpha.mjs': mergedPluginSource('alpha'),
            './beta.mjs': mergedPluginSource('beta'),
            'nx.json': Formatter.formatJson({ plugins: ['./alpha.mjs', './beta.mjs'] }),
        });

        const nx = fileURLToPath(import.meta.resolve('nx/bin/nx'));
        const json = execFileSync(...workspace.spawned(execPath, [nx, 'show', 'project', 'app', '--json'], { encoding: 'utf-8', env: { NX_ISOLATE_PLUGINS: 'false' } }));
        const project = parseJson<{ readonly targets?: Readonly<Record<string, TargetConfiguration>> }>(json);

        expect(project.targets?.['clean']).toMatchObject({
            executor: '@rasm/nx:clean',
            options: {
                commands: [
                    ['echo', 'clean-alpha'],
                    ['echo', 'clean-beta'],
                ],
                cachePatterns: ['app/*.alpha', 'app/*.beta'],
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
        const plugin = Plugin({
            module: import.meta.url,
            glob: '**/marker.txt',
            versionActions: true,
            options: Schema.Struct({
                buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
                checkLintTargetName: Schema.optionalKey(Schema.NonEmptyString),
            }),
            nodes: (_missed, context) => (file) => {
                const root = dirname(file);
                return context.isProject(root)
                    ? {
                          projects: {
                              [root]: {
                                  release: {},
                                  metadata: {
                                      description: Formatter.formatJson({
                                          pluginName: context.pluginName,
                                          ownExec: context.executor('serve'),
                                          nxExec: context.nxExecutor('run'),
                                          buildTarget: context.targetName('build'),
                                          lintTarget: context.targetName('check', 'lint'),
                                          contained: [NxWorkspace.isContained('a/b'), NxWorkspace.isContained('..'), NxWorkspace.isContained('/abs')],
                                          ancestors: NxWorkspace.ancestors('a/b/c'),
                                          projectName: context.readProjectName(root),
                                          manifestPresent: Option.isSome(context.readJson(`${root}/package.json`, Schema.Struct({ name: Schema.String }))),
                                          output: context.resolveOutput('/{workspaceRoot}/.artifacts/out/{projectName}/', root),
                                          rootOutput: context.resolveOutput('/', root),
                                      }),
                                  },
                              },
                          },
                      }
                    : context.unregistered(root);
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
        expect(Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Unknown))(web?.metadata?.description)).toStrictEqual(
            Option.some({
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
            }),
        );
        expect(loose).toStrictEqual({});
    });

    it('re-evaluates workspace matchers when root workspaces change, normalizes roots in readProjectName/resolveOutput/ancestors, and tolerates empty or null sibling name fields', async ({ workspace }) => {
        const plugin = Plugin({
            name: 'test-unregistered-refresh',
            module: import.meta.url,
            glob: '**/marker.txt',
            options: Schema.Struct({}),
            nodes: (_missed, context) => (file) => {
                const root = dirname(file);
                return context.isProject(root)
                    ? {
                          sources: [file],
                          projects: {
                              [root]: {
                                  name: context.readProjectName(`./${root}/`),
                                  metadata: {
                                      description: Formatter.formatJson({
                                          rootName: context.readProjectName(''),
                                          projectOutput: context.resolveOutput('{projectRoot}/dist', ''),
                                          leadingOutput: context.resolveOutput('/.artifacts/out', root),
                                          winAncestors: NxWorkspace.ancestors('a\\b\\c\\'),
                                      }),
                                  },
                              },
                          },
                      }
                    : context.unregistered(root);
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
        expect(Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Unknown))(after.nodes['promoted-loose']?.data.metadata?.description)).toStrictEqual(
            Option.some({
                rootName: 'repo',
                projectOutput: 'dist',
                leadingOutput: '.artifacts/out',
                winAncestors: ['a/b', 'a', '.'],
            }),
        );
    });

    it('skips import type and .d.ts edges in NxWorkspace.imports while preserving runtime imports', ({ workspace }) => {
        workspace.write({
            'package.json': '{ "name": "repo", "private": true }',
            'app/entry.ts': "import type { OnlyType } from './types.ts';\nimport { type AlsoType } from './inline-type.ts';\nimport './ambient.d.ts';\nimport { live } from './runtime.ts';\nexport const out = (value: OnlyType & AlsoType) => [live, value];\n",
            'app/types.ts': 'export type OnlyType = string;\n',
            'app/inline-type.ts': 'export type AlsoType = number;\n',
            'app/ambient.d.ts': 'export type Ambient = boolean;\n',
            'app/runtime.ts': 'export const live = 1;\n',
        });

        const walked = NxWorkspace.imports({ workspaceRoot: workspace.root, file: 'app/entry.ts', follow: true });

        expect(walked.files.map((at) => NxWorkspace.relativize(workspace.root, at)).toSorted()).toStrictEqual(['app/entry.ts', 'app/runtime.ts']);
    });

    it('disables any @scope/nx-<short> plugin generically via NX_DISABLE_PLUGINS', async ({ workspace, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write(provider);
        const scoped = Plugin({ name: '@acme/nx-custom', module: import.meta.url, glob: 'app/package.json', options: Schema.Struct({}), nodes: () => () => ({ projects: { app: { metadata: { description: 'active' } } } }) });
        const run = () => scoped.createNodes?.[1]?.(['app/package.json'], {}, { workspaceRoot: workspace.root, nxJsonConfiguration: {} }) ?? Promise.resolve([]);

        vi.stubEnv('NX_DISABLE_PLUGINS', 'custom');
        const byShort = await run();
        vi.stubEnv('NX_DISABLE_PLUGINS', undefined);
        const enabled = await run();

        expect([byShort, enabled.map(([, { projects }]) => projects?.['app']?.metadata?.description)]).toStrictEqual([[], ['active']]);
    });
});
