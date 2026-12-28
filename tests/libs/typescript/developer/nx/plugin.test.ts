import { execFileSync } from 'node:child_process';
import { chmodSync, existsSync, globSync, readFileSync, realpathSync, statSync, utimesSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, isAbsolute, join, posix, resolve } from 'node:path';
import process, { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { DependencyType, type NxPlugin, parseJson, type ProjectGraph, type TargetConfiguration } from '@nx/devkit';
import manifest from '@rasm/nx/package.json' with { type: 'json' };
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { API } from '@typescript/native/sync';
import { Cause, Effect, Formatter, MutableRef, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = async <O>({ createNodes }: Pick<NxPlugin<O>, 'createNodes'>, workspaceRoot: string, file: string, options?: O) => {
    const results = await createNodes?.[1]([file], options, { workspaceRoot, nxJsonConfiguration: {} });
    return Object.values(results?.[0]?.[1].projects ?? {})[0];
};

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;
const provider = {
    'package.json': '{ "name": "repo", "private": true, "workspaces": ["app", "tools/*"] }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
    'app/package.json': '{ "name": "app", "private": true }',
    'tools/runner/package.json': '{ "name": "@acme/runner", "executors": "./executors.json", "imports": { "#/*": "./*.ts" }, "dependencies": { "@acme/shared": "workspace:*" } }',
    'tools/runner/executors.json': '{ "executors": { "run": { "implementation": "./dist/executors/run/executor", "schema": "./executors/run/schema.json" } } }',
    'tools/runner/executors/run/schema.json': '{ "version": 2 }',
    'tools/runner/executors/run/script.py': 'print(1)\n',
    'tools/runner/executors/run/executor.ts': "import { shared } from '@acme/shared';\nexport default async () => ({ success: shared > 0, late: await import('#/late') });\n",
    'tools/runner/late.ts': 'export const late = 1;\n',
    'tools/runner/plugin.ts': "import { shared } from '@acme/shared';\nexport const name = shared;\n",
    'tools/shared/package.json': '{ "name": "@acme/shared", "exports": { ".": "./index.ts" }, "dependencies": { "@acme/deep": "workspace:*" } }',
    'tools/shared/index.ts': "export { deep as shared } from '@acme/deep';\n",
    'tools/shared/unread.ts': 'export const unread = 1;\n',
    'tools/deep/package.json': '{ "name": "@acme/deep", "exports": { ".": "./index.ts" } }',
    'tools/deep/index.ts': 'export const deep = 1;\n',
};
const inferring = (app: Plugin['ProjectDefinition'], spec: { readonly versionActions?: string } = {}) => Plugin({ name: 'inferring', module: import.meta.url, glob: 'app/package.json', options: Schema.Struct({}), nodes: () => () => ({ projects: { app } }), ...spec });

const executing = (executor: string) => inferring({ targets: { check: { executor, inputs: ['default'] }, shell: { executor: 'nx:run-commands', options: { command: 'true' }, inputs: ['default'] }, 'nx-release-publish': { executor, inputs: ['default'] } } });

const reading = (sources: readonly string[], module = import.meta.url, environment: Plugin['NodeResult']['environment'] = []) =>
    Plugin({
        name: 'reading',
        module,
        glob: 'tool.lock',
        options: Schema.Struct({}),
        nodes:
            (_missed, { workspaceRoot }) =>
            () => ({ sources, installed: [join(workspaceRoot, 'installed.json')], environment, projects: { lib: { name: 'lib', metadata: { description: readFileSync(join(workspaceRoot, 'read.txt'), 'utf-8') } } } }),
    });
const refusing = Plugin({
    name: 'refuser',
    module: import.meta.url,
    glob: '**/project.json',
    options: Schema.Struct({}),
    nodes: (_missed, context) => (file) => (file.startsWith('refused/') ? Effect.fail(new Cause.NoSuchElementError(file)) : { projects: { [dirname(file)]: { metadata: { description: context.namedInput(dirname(file)) } } } }),
});

const contributing = (tool: string, inputs: NonNullable<TargetConfiguration['inputs']>, upgrade: object) =>
    `import { Plugin } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/plugin'))};
import { Schema } from ${Formatter.formatJson(import.meta.resolve('effect'))};
export const { name, createNodes } = Plugin({
    name: ${Formatter.formatJson(tool)},
    module: import.meta.url,
    glob: 'app/package.json',
    options: Schema.Struct({}),
    nodes: (_missed, { upgrade }) => () => ({
        projects: {
            app: {
                clean: ${Formatter.formatJson({ commands: [[tool, 'clean']], cachePatterns: [`app/*.${tool}`] })},
                targets: [${Formatter.formatJson({ verb: 'check', merge: true, technology: tool, target: { executor: `${manifest.name}:run`, cache: true, options: { commands: [[tool, 'check']] }, inputs } })}, upgrade(${Formatter.formatJson({ inputs: [], options: { commands: [{ apply: [tool, 'upgrade'] }] }, ...upgrade })})],
            },
        },
    }),
});\n`;

// --- [TESTS] ---------------------------------------------------------------------------

describe('declarations', () => {
    it('compile beside the nx npm serves, which declares none of what our patch adds to it', () => {
        const checkout = resolve(import.meta.dirname, '../../../../..');
        const library = dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json')));
        const added = globSync('.config/patches/pnpm/nx@*.patch', { cwd: checkout })
            .flatMap((patch) => readFileSync(join(checkout, patch), 'utf-8').split(/^diff --git a\//mv))
            .map((section) => ({
                file: section.slice(0, section.indexOf(' ')),
                lines: new Set(
                    section
                        .split('\n')
                        .filter((line) => line.startsWith('+'))
                        .map((line) => line.slice(1)),
                ),
            }))
            .filter(({ file }) => file.endsWith('.d.ts'));
        const nx = dirname(realpathSync(createRequire(join(library, 'package.json')).resolve('nx/package.json')));
        const published = added.map(({ file, lines }) => {
            const path = join(nx, file);
            const publishedLines = readFileSync(path, 'utf-8')
                .split('\n')
                .filter((line) => !lines.has(line));
            return [path, publishedLines.join('\n')] as const;
        });
        using api = new API({ cwd: checkout });
        const { options } = api.parseConfigFile(join(checkout, '.config/typescript/node.json'));
        const sources = globSync('**/*.ts', { cwd: library, exclude: ['dist/**', 'node_modules/**'] }).map((source) => join(library, source));
        const compilerOptions = { ...Struct.omit(options, ['plugins']), Effect: undefined };
        using snapshot = api.createSnapshot({ fileSystem: { kind: 'layer', files: Object.fromEntries(published) }, createPrograms: [{ rootFiles: sources, compilerOptions }] });
        const [program] = snapshot.operation.createdPrograms;

        expect(added.map(({ file }) => file)).toContain('dist/src/config/workspace-json-project-json.d.ts');
        expect(program.getSemanticDiagnostics(sources).map(({ fileName, code, text }) => ({ fileName, code, text }))).toStrictEqual([]);
    });
});

describe('executor inputs', () => {
    it('hashes the executor import closure for the runner but excludes it for the shell target', async ({ workspace }) => {
        const graph = await workspace
            .write(provider)
            .install(...['runner', 'shared', 'deep'].map((tool) => pathToFileURL(join(workspace.root, 'tools', tool, 'package.json')).href))
            .graph(executing('@acme/runner:run'));

        const targets = ['check', 'nx-release-publish', 'shell'];
        const paths = await Array.fromAsync(targets, async (target) => {
            const { files } = await workspace.planned({ graph, project: 'app', target });
            return [target, files.filter((file) => file.startsWith('tools/')).toSorted()] as const;
        });
        const closure = ['tools/deep/index.ts', 'tools/runner/executors/run/executor.ts', 'tools/runner/executors/run/schema.json', 'tools/runner/executors/run/script.py', 'tools/runner/late.ts', 'tools/shared/index.ts'];

        expect(Object.fromEntries(paths)).toStrictEqual({ check: closure, 'nx-release-publish': closure, shell: [] });
    });

    it.for([
        { case: 'linked from outside the workspace', base: {}, executor: `${manifest.name}:clean`, installed: [fileURLToPath(import.meta.resolve('@rasm/nx/package.json'))] },
        { case: 'installed in node_modules with a project.json', base: { 'node_modules/@acme/runner/package.json': '{ "name": "@acme/runner", "version": "1.0.0" }', 'node_modules/@acme/runner/project.json': '{}' }, executor: '@acme/runner:run', installed: [], externalDependencies: ['@acme/runner'] },
        { case: 'held by no workspace member', base: { 'package.json': '{ "name": "repo", "private": true, "workspaces": ["app"] }' }, executor: '@acme/runner:run', installed: ['tools/runner/package.json'] },
        { case: 'available in the host process but absent from the workspace', base: {}, executor: `${manifest.name}:clean`, installed: [] },
    ])('targets keep their stated inputs and hash a versioned executor package $case', async ({ base, executor, installed, externalDependencies = [] }, { workspace }) => {
        const graph = await workspace
            .write({ ...provider, ...base })
            .install(...installed.map((manifestPath) => pathToFileURL(resolve(workspace.root, manifestPath)).href))
            .graph(executing(executor));

        const inputs = ['default', { externalDependencies }];

        expect(graph.nodes['app']?.data.targets).toMatchObject({ check: { inputs }, 'nx-release-publish': { inputs } });
    });
});

describe('Plugin.configInputs', () => {
    it('tracks every file a config loads outside its folder, each tsconfig it extends, and the projects generating code for it', ({ workspace }) => {
        workspace.write({
            'tsconfig.base.json': '{ "compilerOptions": { "strict": true } }',
            'shared/tsconfig.shared.json': '{ "extends": "../tsconfig.base.json", "compilerOptions": { "target": "es2024" } }',
            'app/sub/tsconfig.json': '{ "extends": "../../shared/tsconfig.shared.json", "compilerOptions": { "jsx": "react-jsx" } }',
            'app/tsconfig.json': '{ "extends": "./sub/tsconfig.json" }',
        });

        const { dependsOn, inputs } = Plugin.configInputs({ workspaceRoot: workspace.root, root: 'app', input: 'default', loaded: ['app/vite.config.ts', 'app/sub/index.ts', 'extra/settings.ts'], packages: ['vite'], codegen: 'codegen' });

        expect(dependsOn).toStrictEqual(['codegen', '^codegen']);
        expect(inputs).toStrictEqual([
            '^default',
            '{workspaceRoot}/app/sub/index.ts',
            '{workspaceRoot}/extra/settings.ts',
            { json: '{workspaceRoot}/app/sub/tsconfig.json', fields: ['compilerOptions'], excludeFields: ['compilerOptions.plugins'] },
            { json: '{workspaceRoot}/shared/tsconfig.shared.json', fields: ['compilerOptions'], excludeFields: ['compilerOptions.plugins'] },
            { dependentTasksOutputFiles: '**/!(*.tsbuildinfo)', transitive: true },
            { externalDependencies: ['vite'] },
        ]);
    });
});

describe('Plugin.imports', () => {
    it.for([
        { source: "import './a.ts';", reached: ['app/a.ts'] },
        { source: "export const late = import('./a.ts');", reached: ['app/a.ts'] },
        { source: "import './ambient.d.ts';", reached: [] },
        { source: "import type { A } from './a.ts';", reached: [] },
        { source: "import type {\n    A,\n} from './a.ts';", reached: [] },
        { source: "import { type A } from './a.ts';", reached: ['app/a.ts'] },
        { source: "import { type A, live } from './a.ts';", reached: ['app/a.ts'] },
        { source: "import type * as A from './a.ts';", reached: [] },
        { source: "import type from './a.ts';", reached: ['app/a.ts'] },
        { source: "export type Local = string;\nexport { live } from './a.ts';", reached: ['app/a.ts'] },
        { source: "const quoted = `\nimport type { A } from './a.ts';\n`;\nexport { live } from './a.ts';", reached: ['app/a.ts'] },
        { source: "const address = 'https://example.com/*';\nexport { live } from './a.ts';", reached: ['app/a.ts'] },
        { source: "import type { A } from './a.ts';\nexport { live } from '../a.ts';", reached: ['a.ts'] },
    ])('reaches $reached at runtime from $source', ({ source, reached }, { workspace }) => {
        workspace.write({ 'package.json': '{ "name": "repo" }', 'a.ts': 'export const live = 1;\n', 'app/a.ts': 'export const live = 1;\n', 'app/ambient.d.ts': 'export type Ambient = boolean;\n', 'app/entry.ts': `${source}\n` });

        const { files } = Plugin.imports({ workspaceRoot: workspace.root, file: 'app/entry.ts', follow: true });

        expect(files.map((path) => NxWorkspace.relativize(workspace.root, path)).filter((path) => path !== 'app/entry.ts')).toStrictEqual(reached);
    });

    it('looks a package up once for each module importing it, in a walk of no graph', ({ workspace }) => {
        workspace.write({ 'package.json': '{ "name": "repo" }', 'node_modules/dep/package.json': '{ "name": "dep", "version": "1.0.0" }', 'app/a.ts': "import 'dep';\nexport const live = 1;\n", 'app/entry.ts': "import 'dep';\nexport { live } from './a.ts';\n" });
        const lookups = vi.spyOn(NxWorkspace, 'findManifest');

        const { packages } = Plugin.imports({ workspaceRoot: workspace.root, file: 'app/entry.ts', follow: true });

        expect(packages).toStrictEqual(['dep']);
        expect(lookups.mock.calls.map(([name, from]) => `${name} from ${NxWorkspace.relativize(workspace.root, String(from))}`).toSorted()).toStrictEqual(['dep from app/a.ts', 'dep from app/entry.ts']);
    });
});

describe('cached entries', () => {
    it.for([
        { location: 'shared', directory: (root: string) => join(root, 'data'), stored: [true, false, false] },
        { location: 'relative', directory: () => 'data', stored: [false, true, true] },
    ])('serve the workspace they were read from under a $location data directory, and a hit writes nothing', async ({ directory, stored }, { workspace }) => {
        const first = join(workspace.root, 'first');
        const second = join(workspace.root, 'second');
        workspace.write({ 'first/nx.json': '{}', 'first/read.txt': 'first', 'first/tool.lock': '1', 'second/nx.json': '{}', 'second/read.txt': 'second', 'second/tool.lock': '1' });
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', directory(workspace.root));
        const plugin = reading(['tool.lock']);
        const read = (root: string) => inferred(plugin, root, 'tool.lock').then((lib) => lib?.metadata?.description);

        const initial = [await read(first), await read(second)];
        const cached = resolve(first, directory(workspace.root), 'reading.hash');
        utimesSync(cached, 1000, 1000);
        workspace.write({ 'first/read.txt': 'edited', 'second/read.txt': 'edited' });
        const warm = await read(first);
        const { mtimeMs } = statSync(cached);
        workspace.write({ 'first/installed.json': '1' });
        const afterEdit = [await read(first), await read(second)];

        expect([initial, warm, mtimeMs, afterEdit]).toStrictEqual([['first', 'second'], 'first', 1_000_000, ['edited', 'second']]);
        expect([workspace.root, first, second].map((root) => existsSync(join(root, 'data/reading.hash')))).toStrictEqual(stored);
    });

    it('are stored once more after the list of workspaces changed, and by no later hit', async ({ workspace }) => {
        const plugin = reading(['tool.lock']);
        const cached = NxWorkspace.dataDirectory(workspace.root, 'reading.hash');
        const stores = async () => {
            utimesSync(cached, 1000, 1000);
            await inferred(plugin, workspace.root, 'tool.lock');
            return statSync(cached).mtimeMs !== 1_000_000;
        };
        workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'read.txt': 'first', 'pnpm-workspace.yaml': 'packages: [app]\n' });
        await inferred(plugin, workspace.root, 'tool.lock');

        const unchanged = await stores();
        workspace.write({ 'pnpm-workspace.yaml': 'packages: [app, tools]\n' });

        expect([unchanged, await stores(), await stores()]).toStrictEqual([false, true, false]);
    });

    it('read an installed file again only where its size or time differs, and keep the inference where its content is equal', async ({ workspace }) => {
        const plugin = reading(['tool.lock']);
        const described = (text: string) => inferred(plugin, workspace.write({ 'read.txt': text }).root, 'tool.lock').then((lib) => lib?.metadata?.description);
        const installed = join(workspace.root, 'installed.json');
        workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'installed.json': 'one' });
        const first = await described('first');

        chmodSync(installed, 0);
        const unread = await described('second');
        chmodSync(installed, 0o644);
        utimesSync(installed, 1000, 1000);
        const equal = await described('third');
        workspace.write({ 'installed.json': 'two' });
        const edited = await described('fourth');

        expect([first, unread, equal, edited]).toStrictEqual(['first', 'first', 'first', 'fourth']);
    });

    it.for([
        { case: 'a named variable changes', set: { PLUGIN_MODE: 'release' }, description: 'second' },
        { case: 'a variable of a named prefix appears', set: { PLUGIN_EXTRA_B: '2' }, description: 'second' },
        { case: 'a case-insensitive variable appears with a different spelling', set: { Plugin_External: '1' }, description: 'second' },
        { case: 'an unnamed variable appears', set: { PLUGIN_OTHER: '1' }, description: 'first' },
    ])('answer $description after $case', async ({ set, description }, { workspace }) => {
        vi.stubEnv('PLUGIN_MODE', 'dev');
        vi.stubEnv('PLUGIN_EXTRA_A', '1');
        const plugin = reading(['tool.lock'], import.meta.url, ['PLUGIN_MODE', 'PLUGIN_EXTRA_*', { ignoreCase: 'PLUGIN_EXTERNAL' }]);
        await inferred(plugin, workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'read.txt': 'first' }).root, 'tool.lock');

        workspace.write({ 'read.txt': 'second' });
        Record.toEntries<string, string>(set).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });

        await expect(inferred(plugin, workspace.root, 'tool.lock')).resolves.toMatchObject({ metadata: { description } });
    });

    it('outlive an edit to a listed file and end once a listed file is added or removed', async ({ workspace }) => {
        const calls = MutableRef.make(0);
        const listed = Plugin({ name: 'test-listings', module: import.meta.url, glob: 'tool.lock', options: Schema.Struct({}), nodes: () => () => ({ sources: ['tool.lock'], listings: ['specs/*.spec.ts'], projects: { lib: { name: 'lib', metadata: { description: `run:${MutableRef.incrementAndGet(calls)}` } } } }) });
        workspace.write({ 'nx.json': '{}', 'tool.lock': '1', 'specs/a.spec.ts': 'export const a = 1;\n' });

        const initial = await workspace.graph(listed);
        const contentEdited = await workspace.write({ 'specs/a.spec.ts': 'export const a = 2;\n' }).graph(listed);
        const fileAdded = await workspace.write({ 'specs/b.spec.ts': 'export const b = 1;\n' }).graph(listed);
        const fileRemoved = await workspace.write({ 'specs/b.spec.ts': null }).graph(listed);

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
    ])('are read anew ($rereads) after writing $edited', async ({ edited, rereads }, { workspace }) => {
        const modules = { 'plugin/index.ts': "export { nested } from './nested/index.ts';\n", 'plugin/nested/index.ts': "export const nested = require.resolve('../worker.ts');\n", 'plugin/worker.ts': 'export const worker = 1;\n' };
        workspace.write({ ...provider, ...modules, 'plugin/unread.ts': 'export const unread = 1;\n', 'pnpm-lock.yaml': 'lockfileVersion: 9.0\n', 'tool.lock': 'first\n', 'read.txt': 'first', 'lib/index.ts': '' });
        Record.keys(modules).forEach((file) => {
            utimesSync(join(workspace.root, file), 0, 0);
        });
        const plugin = reading(['tools/shared/index.ts'], pathToFileURL(join(workspace.root, 'plugin/index.ts')).href);
        await workspace.graph(plugin);
        const unchangedGraph = await workspace.write({ 'read.txt': 'second' }).graph(plugin);

        const graph = await workspace.write(edited).graph(plugin);

        expect([unchangedGraph.nodes['lib']?.data.metadata?.description, graph.nodes['lib']?.data.metadata?.description]).toStrictEqual(['first', rereads ? 'second' : 'first']);
    });
});

describe('answers of a program', () => {
    const Unit = Schema.Struct({ text: Schema.String });
    const refuse = (file: string, text: string) => (text === 'refused' ? Result.fail(new Cause.UnknownError(undefined, `${file} is refused`)) : Result.succeed({ text }));
    const asking = (
        runs: MutableRef.MutableRef<readonly (readonly string[])[]>,
        { name = 'asking', key = 'first', glob = 'units/*.txt', also = [], siblings = [], schema = Unit }: { readonly name?: string; readonly key?: string; readonly glob?: string; readonly siblings?: readonly string[]; readonly also?: readonly string[]; readonly schema?: Schema.Codec<typeof Unit.Type, unknown> } = {},
    ) =>
        Plugin({
            name,
            module: import.meta.url,
            glob,
            options: Schema.Struct({}),
            nodes: Effect.fnUntraced(function* (missed, { answers, workspaceRoot }) {
                const read = (file: string) => readFileSync(join(workspaceRoot, file), 'utf-8');
                const answersByFile = yield* answers({
                    name: 'units',
                    key,
                    schema,
                    files: missed,
                    tracks: (_, file) => ({ sources: [file, ...also] }),
                    answer: (stale) =>
                        Effect.sync(() => {
                            MutableRef.update(runs, (earlier) => [...earlier, stale.toSorted()]);
                            return Record.fromIterableWith([...stale, ...siblings], (file) => [file, refuse(file, read(file))]);
                        }),
                });
                return (file: string) =>
                    Effect.fromNullishOr(answersByFile.get(file)).pipe(
                        Effect.flatMap(Effect.fromResult),
                        Effect.map(({ text }) => ({ sources: ['code.txt'], projects: { [file]: { name: file, metadata: { description: `${text} ${read('code.txt')}` } } } })),
                    );
            }),
        });
    const units = { 'nx.json': '{}', 'code.txt': 'one', 'extra.txt': 'one', 'units/a.txt': 'a', 'units/b.txt': 'b' };
    const both = ['units/a.txt', 'units/b.txt'];
    const described = ({ nodes }: Awaited<ReturnType<Workspace['graph']>>) => both.map((file) => nodes[file]?.data.metadata?.description);

    it.for([
        { change: 'a file no answer tracks', files: {}, options: {}, stale: [], text: 'a' },
        { change: 'the file one answer tracks', files: { 'units/a.txt': 'edited' }, options: {}, stale: [['units/a.txt']], text: 'edited' },
        { change: 'what the plugin tracks', files: {}, options: { also: ['extra.txt'] }, stale: [both], text: 'a' },
        { change: 'the program', files: {}, options: { key: 'second' }, stale: [both], text: 'a' },
        { change: 'the shape of an answer', files: {}, options: { schema: Schema.Struct({ text: Schema.fromJsonString(Schema.String) }) }, stale: [both], text: 'a' },
    ])('run the program for $stale once $change changes, and every project is inferred again', async ({ files, options, stale, text }, { workspace }) => {
        const first = MutableRef.make<readonly (readonly string[])[]>([]);
        const second = MutableRef.make<readonly (readonly string[])[]>([]);
        await workspace.write(units).graph(asking(first));

        const graph = await workspace.write({ ...files, 'code.txt': 'two' }).graph(asking(second, options));

        expect([MutableRef.get(first), MutableRef.get(second), described(graph)]).toStrictEqual([[both], stale, [`${text} two`, 'b two']]);
    });

    it('leave a refused file to the next graph, and the graph names it', async ({ workspace }) => {
        const runs = MutableRef.make<readonly (readonly string[])[]>([]);
        const plugin = asking(runs);

        await expect(workspace.write({ ...units, 'units/a.txt': 'refused' }).graph(plugin)).rejects.toThrow('units/a.txt is refused');
        await expect(workspace.graph(plugin)).rejects.toThrow('units/a.txt is refused');

        expect(MutableRef.get(runs)).toStrictEqual([both, ['units/a.txt']]);
    });

    it('keep what the program answers beyond the files it ran for', async ({ workspace }) => {
        const runs = MutableRef.make<readonly (readonly string[])[]>([]);
        const sweeping = (glob: string) => asking(runs, { glob, siblings: both });

        await workspace.write(units).graph(sweeping('units/a.txt'));
        await workspace.graph(sweeping('units/*.txt'));

        expect(MutableRef.get(runs)).toStrictEqual([['units/a.txt']]);
    });

    it('run the program once for each file that plugins of one graph ask for', async ({ workspace }) => {
        const runs = MutableRef.make<readonly (readonly string[])[]>([]);
        const context = { workspaceRoot: workspace.write(units).root, nxJsonConfiguration: {} };

        await Promise.all([asking(runs, { name: 'first' }).createNodes?.[1](['units/a.txt'], {}, context), asking(runs, { name: 'second' }).createNodes?.[1](both, {}, context)]);

        expect(MutableRef.get(runs).flat().toSorted()).toStrictEqual(both);
    });
});

describe('inferred projects', () => {
    it('tag a release project, give it the version actions of the plugin, and attach what its release targets write', async ({ workspace }) => {
        const releasable: Plugin['ProjectDefinition'] = { release: {}, targets: [{ verb: 'build', release: true, target: { command: 'true', outputs: ['{projectRoot}/dist'] } }] };
        workspace.write(provider);

        const released = await inferred(inferring(releasable, { versionActions: '@acme/version-actions' }), workspace.root, 'app/package.json', { buildTargetName: 'compile' });
        const unversioned = await inferred(inferring(releasable), workspace.root, 'app/package.json');

        expect(released).toMatchObject({ tags: ['release'], release: { version: { versionActions: '@acme/version-actions' } }, targets: { compile: { command: 'true' }, attach: { executor: `${manifest.name}:attach`, dependsOn: ['...', 'compile'] } } });
        expect(unversioned?.tags).toBeUndefined();
    });

    it('take the name and version actions of the package holding the plugin', async ({ workspace }) => {
        const plugin = Plugin({
            module: import.meta.resolve('@rasm/nx/plugin'),
            glob: 'app/package.json',
            versionActions: true,
            options: Schema.Struct({}),
            nodes:
                (_missed, { executor }) =>
                () => ({ projects: { app: { release: {}, targets: { serve: { executor: executor('serve') } } } } }),
        });

        await expect(inferred(plugin, workspace.write(provider).root, 'app/package.json')).resolves.toMatchObject({ release: { version: { versionActions: `${manifest.name}/version-actions` } }, targets: { serve: { executor: `${manifest.name}:serve` } } });
    });

    it('rename targets as the options of the plugin state', async ({ workspace }) => {
        const plugin = inferring({
            targets: [
                { verb: 'build', target: { command: 'true' } },
                { verb: 'pack', target: { command: 'true' } },
            ],
        });

        const app = await inferred(plugin, workspace.write(provider).root, 'app/package.json', { buildTargetName: 'compile', packTargetName: 'tarball' });

        expect(Record.keys(app?.targets ?? {}).toSorted()).toStrictEqual(['compile', 'tarball']);
    });

    it('survive a file the plugin refuses or whose manifest is unreadable, and each such file is named', async ({ workspace }) => {
        workspace.write({ 'nested/broken/project.json': '{', 'lib/project.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }', 'nested/nx.json': '{}', 'nested/lib/project.json': '{ "namedInputs": { "production": ["{projectRoot}/src/**"] } }' });

        const nodes = refusing.createNodes?.[1];
        const failure = await Promise.resolve(nodes?.(['lib/project.json', 'broken/project.json', 'refused/project.json'], {}, { workspaceRoot: join(workspace.root, 'nested'), nxJsonConfiguration: {} })).catch((error: unknown) => error);

        expect(failure).toMatchObject({
            errors: ['broken', 'refused'].map((folder): readonly [string, { readonly message: unknown }] => [`${folder}/project.json`, { message: expect.stringContaining(join(folder, 'project.json')) }]),
            partialResults: [['lib/project.json', { projects: { lib: { metadata: { description: 'production' } } } }]],
        });
    });

    it.for([
        { sourceFile: 'lib/index.ts', type: DependencyType.static },
        { sourceFile: 'lib/ignored.ts', type: DependencyType.implicit },
        { sourceFile: 'app/index.ts', type: DependencyType.implicit },
    ])('depend on each other by a $type edge where $sourceFile states it', async ({ sourceFile, type }, { workspace }) => {
        const graph = await workspace
            .write({ '.gitignore': 'ignored.ts\n', 'app/project.json': '{ "name": "app" }', 'app/index.ts': '', 'lib/project.json': '{ "name": "lib" }', 'lib/index.ts': '', 'lib/ignored.ts': '' })
            .graph(Plugin({ name: 'linker', module: import.meta.url, glob: '**/project.json', dependencies: true, options: Schema.Struct({}), nodes: () => (file) => ({ projects: { [dirname(file)]: {} }, edges: [{ source: 'lib', target: 'app', type: DependencyType.static, sourceFile }] }) }));

        expect(graph.dependencies['lib']).toStrictEqual([{ source: 'lib', target: 'app', type }]);
    });

    it.for([
        { options: {}, keepGoing: true },
        { options: { keepGoing: false }, keepGoing: false },
    ])('run every command of a check past a failure ($keepGoing) where it states $options', async ({ options, keepGoing }, { workspace }) => {
        const plugin = inferring({ targets: [{ verb: 'check', target: { executor: `${manifest.name}:run`, options: { commands: [['lint'], ['types']], ...options } } }] });

        await expect(inferred(plugin, workspace.write(provider).root, 'app/package.json')).resolves.toHaveProperty('targets.check.options.keepGoing', keepGoing);
    });

    it.for([
        { case: 'a target declares outputs', app: { targets: { build: { command: 'tsc', outputs: ['{projectRoot}/dist'] } } }, clean: { executor: `${manifest.name}:clean` } },
        { case: 'the plugin contributes cache patterns', app: { clean: { cachePatterns: ['app/*.cache'] } }, clean: { executor: `${manifest.name}:clean`, configurations: { cache: { cache: true } } } },
        { case: 'every target declares no or empty outputs', app: { targets: { build: { command: 'vite' }, test: { command: 'vitest', outputs: [] } } }, clean: undefined },
    ])('hold the clean target $clean where $case', async ({ app, clean }, { workspace }) => {
        const project = await inferred(inferring(app), workspace.write(provider).root, 'app/package.json');

        expect(project?.targets?.['clean']).toStrictEqual(clean === undefined ? undefined : expect.objectContaining(clean));
    });

    it('hold one clean target of every contribution they state, each command in the folder of its own', async ({ workspace }) => {
        const app: Plugin['ProjectDefinition'] = {
            clean: [
                { cwd: 'app', commands: [['first', 'clean']], patterns: ['app/*.first'], dependsOn: ['stop'], metadata: { description: 'Clears first' } },
                { cwd: 'tools', cacheCommands: [['second', 'prune']], cachePatterns: ['app/*.second'], dependsOn: ['halt'], parallelism: false, metadata: { description: 'Clears second' } },
                { cachePatterns: ['app/*.third'] },
            ],
        };

        const project = await inferred(inferring(app), workspace.write(provider).root, 'app/package.json');

        expect(project?.targets?.['clean']).toStrictEqual({
            executor: `${manifest.name}:clean`,
            dependsOn: ['...', 'stop', 'halt'],
            inputs: [],
            parallelism: false,
            options: { commands: ['...', { cwd: 'app', command: ['first', 'clean'] }], patterns: ['...', 'app/*.first'], cacheCommands: ['...', { cwd: 'tools', command: ['second', 'prune'] }], cachePatterns: ['...', 'app/*.second', 'app/*.third'] },
            configurations: { cache: { cache: true } },
            metadata: { description: 'Clears first. Clears second' },
        });
    });

    it('share with other plugins what only a later upgrade row of theirs states', async ({ workspace }) => {
        const row = (tool: string, target: object): Plugin['TargetRow'] => ({ verb: 'upgrade', target: { executor: `${manifest.name}:upgrade`, options: { commands: [{ apply: [tool] }] }, ...target } });

        const project = await inferred(inferring({ targets: [row('first', {}), row('second', { dependsOn: ['stop'] })] }), workspace.write(provider).root, 'app/package.json');

        expect(project?.targets?.['upgrade']).toMatchObject({ dependsOn: ['...', 'stop'], options: { commands: ['...', { apply: ['first'] }, { apply: ['second'] }] } });
    });

    it('state no clean target where they contribute an empty list of removals', async ({ workspace }) => {
        await expect(inferred(inferring({ clean: [] }), workspace.write(provider).root, 'app/package.json')).resolves.toStrictEqual({});
    });

    it('share the clean and upgrade commands every plugin contributes to a project, and give each check its own row under one join selecting every file any row reads', ({ workspace }) => {
        workspace
            .install(import.meta.resolve('nx/package.json'))
            .write({
                ...provider,
                './alpha.mjs': contributing('alpha', ['default', '!{projectRoot}/*.md', '{workspaceRoot}/app/alpha.lock'], { parallelism: false }),
                './beta.mjs': contributing('beta', ['default', { dependentTasksOutputFiles: 'app/beta.d.ts' }], {}),
                'nx.json': Formatter.formatJson({ plugins: ['./alpha.mjs', './beta.mjs'] }),
            });

        const { targets } = parseJson<{ readonly targets?: Readonly<Record<string, TargetConfiguration>> }>(execFileSync(...workspace.spawned(execPath, [NX, 'show', 'project', 'app', '--json'], { encoding: 'utf-8', env: { NX_ISOLATE_PLUGINS: 'false' } })));

        const none = { externalDependencies: [] };

        expect(targets).toMatchObject({
            clean: {
                options: {
                    commands: [
                        ['alpha', 'clean'],
                        ['beta', 'clean'],
                    ],
                    cachePatterns: ['app/*.alpha', 'app/*.beta'],
                },
                configurations: { cache: { cache: true } },
            },
            check: {
                executor: 'nx:noop',
                dependsOn: [{ target: 'check--*', params: 'forward' }],
                inputs: [{ fileset: '{projectRoot}/**/*' }, { fileset: '{workspaceRoot}/app/alpha.lock' }, none, { fileset: '{projectRoot}/**/*' }, { dependentTasksOutputFiles: 'app/beta.d.ts', transitive: true }, none],
                metadata: { technologies: ['alpha', 'beta'] },
            },
            'check--alpha': { cache: true, executor: 'nx:run-commands', options: { command: 'alpha check' }, inputs: ['default', '!{projectRoot}/*.md', '{workspaceRoot}/app/alpha.lock', none] },
            'check--beta': { cache: true, executor: 'nx:run-commands', options: { command: 'beta check' }, inputs: ['default', { dependentTasksOutputFiles: 'app/beta.d.ts' }, none] },
            upgrade: { parallelism: false, options: { commands: [{ apply: ['alpha', 'upgrade'] }, { apply: ['beta', 'upgrade'] }] } },
        });
    });

    it.for([
        { case: 'project.json over package.json', files: { 'web/project.json': '{ "name": "stated" }', 'web/package.json': '{ "name": "@acme/web", "nx": { "name": "web-app" } }' }, name: 'stated' },
        { case: 'the nx entry of package.json over its name', files: { 'web/package.json': '{ "name": "@acme/web", "nx": { "name": "web-app" } }' }, name: 'web-app' },
        { case: 'package.json where its nx entry is empty', files: { 'web/package.json': '{ "name": "@acme/web", "nx": { "name": "" } }' }, name: '@acme/web' },
        { case: 'the folder where every manifest leaves the name empty', files: { 'web/project.json': '{ "name": "" }', 'web/package.json': '{ "name": "" }' }, name: 'web' },
        { case: 'the folder where a manifest is unreadable', files: { 'web/project.json': '{' }, name: 'web' },
    ])('are named $name by $case', async ({ files, name }, { workspace }) => {
        const plugin = Plugin({
            name: 'naming',
            module: import.meta.url,
            glob: '**/marker.txt',
            options: Schema.Struct({}),
            nodes:
                (_missed, { readProjectName }) =>
                (file) => ({ projects: { [dirname(file)]: { name: readProjectName(`./${dirname(file)}/`) } } }),
        });

        await expect(inferred(plugin, workspace.write(files).root, 'web/marker.txt')).resolves.toHaveProperty('name', name);
    });

    it('appear once the workspace patterns of the root manifest match their folder', async ({ workspace }) => {
        const plugin = Plugin({
            name: 'members',
            module: import.meta.url,
            glob: '**/marker.txt',
            options: Schema.Struct({}),
            nodes:
                (_missed, { isProject }) =>
                (file) =>
                    isProject(dirname(file)) ? { projects: { [dirname(file)]: { metadata: { description: 'inferred' } } } } : {},
        });
        const members = (...folders: readonly string[]) => Formatter.formatJson({ name: 'repo', private: true, workspaces: folders });

        const outside = await workspace.write({ 'nx.json': '{}', 'package.json': members('apps/*'), 'loose/package.json': '{ "name": "loose" }', 'loose/marker.txt': '' }).graph(plugin);
        const inside = await workspace.write({ 'package.json': members('apps/*', 'loose') }).graph(plugin);

        expect([outside.nodes['loose'], inside.nodes['loose']?.data.metadata?.description]).toStrictEqual([undefined, 'inferred']);
    });

    it.for(['@acme/nx-custom', 'acme-nx-custom', 'custom', 'other, custom'])('run where NX_ENABLED_PLUGINS is %s', async (enabled, { workspace }) => {
        const plugin = Plugin({ name: '@acme/nx-custom', module: import.meta.url, glob: 'app/package.json', options: Schema.Struct({}), nodes: () => () => ({ projects: { app: {} } }) });
        workspace.write(provider);

        vi.stubEnv('NX_ENABLED_PLUGINS', 'cust,nx-custom-other');
        const stopped = await inferred(plugin, workspace.root, 'app/package.json');
        vi.stubEnv('NX_ENABLED_PLUGINS', enabled);
        const running = await inferred(plugin, workspace.root, 'app/package.json');

        expect([stopped, running]).toStrictEqual([undefined, {}]);
    });

    it('inherit a configuration only where it runs, keeping any configuration the command or dependency names', () => {
        const configurations = { native: {}, release: {}, asan: {}, debug: {} };
        const elsewhere = NxWorkspace.Platform.literals.filter((platform) => platform !== process.platform);
        const build = { executor: 'nx:noop', defaultConfiguration: 'native', configurations, metadata: { configurations: { release: { platforms: elsewhere }, asan: { platforms: [process.platform] } } } };
        const pack = { executor: 'nx:noop', configurations, dependsOn: ['build', '^build'] };
        const test = { executor: 'nx:noop', configurations, dependsOn: [{ target: 'build', projects: ['core'], configuration: 'release' }] };
        const graph: ProjectGraph = { nodes: { app: { name: 'app', type: 'app', data: { root: 'app', targets: { build, pack, test } } }, core: { name: 'core', type: 'lib', data: { root: 'core', targets: { build } } } }, dependencies: { app: [{ type: DependencyType.static, source: 'app', target: 'core' }], core: [] } };
        const tasks = (target: string, configuration: string) => Record.keys(createTaskGraph(graph, {}, ['app'], [target], configuration, {}).tasks).toSorted();

        expect(tasks('pack', 'release')).toStrictEqual(['app:build:native', 'app:pack:release', 'core:build:native']);
        expect(tasks('pack', 'asan')).toStrictEqual(['app:build:asan', 'app:pack:asan', 'core:build:asan']);
        expect(tasks('pack', 'debug')).toStrictEqual(['app:build:debug', 'app:pack:debug', 'core:build:debug']);
        expect(tasks('build', 'release')).toStrictEqual(['app:build:release']);
        expect(tasks('test', 'asan')).toStrictEqual(['app:test:asan', 'core:build:release']);
    });

    it('keep the rows other systems run uncached and without inputs, and release a project where its release rows run', async ({ workspace }) => {
        const elsewhere = NxWorkspace.Platform.literals.filter((platform) => platform !== process.platform);
        const row = (verb: string, platforms: typeof elsewhere, release = false): Plugin['TargetRow'] => ({ verb, release, platforms, target: { command: 'true' } });
        const plugin = Plugin({
            name: 'systems',
            module: import.meta.url,
            glob: '**/package.json',
            options: Schema.Struct({}),
            nodes: () => (file) => ({ projects: { [dirname(file)]: { release: { version: {} }, targets: [row('build', elsewhere), row('pack', dirname(file) === 'far' ? elsewhere : [...NxWorkspace.Platform.literals], true)] } } }),
        });

        const { nodes } = await workspace.write({ 'nx.json': '{}', 'package.json': '{ "name": "repo", "private": true, "workspaces": ["near", "far"] }', 'near/package.json': '{ "name": "near", "private": true }', 'far/package.json': '{ "name": "far", "private": true }' }).graph(plugin);

        expect(Record.map(Struct.pick(nodes, ['near', 'far']), ({ data: { tags = [], targets = {} } }) => [tags.includes('release'), Record.map(targets, ({ cache, inputs, metadata }) => [cache === false && inputs?.length === 0, NxWorkspace.placement(metadata).platforms])])).toStrictEqual({
            near: [true, { attach: [false, NxWorkspace.Platform.literals], build: [true, elsewhere], pack: [false, NxWorkspace.Platform.literals] }],
            far: [false, { attach: [true, elsewhere], build: [true, elsewhere], pack: [true, elsewhere] }],
        });
    });
});

describe('pack target', () => {
    const packing = (outputPath: string) =>
        Plugin({
            name: 'packing',
            module: import.meta.url,
            glob: '**/manifest.json',
            options: Schema.Struct({}),
            nodes:
                (_missed, { pack }) =>
                (file) => ({ projects: { [dirname(file)]: { targets: [pack(dirname(file), { name: 'web.zip', outputPath, dependsOn: ['build'], metadata: { description: 'Packs the project' } })] } } }),
        });

    it.for([
        { outputPath: '{workspaceRoot}/.artifacts/{projectName}', archive: '{workspaceRoot}/.artifacts/web-app/web.zip' },
        { outputPath: '/.artifacts/{projectName}/', archive: '{workspaceRoot}/.artifacts/web-app/web.zip' },
        { outputPath: '{projectRoot}', archive: '{workspaceRoot}/apps/web/web.zip' },
        { outputPath: '/', archive: '{workspaceRoot}/web.zip' },
    ])('writes $archive where the output folder is $outputPath', async ({ outputPath, archive }, { workspace }) => {
        workspace.write({ 'apps/web/package.json': '{ "name": "web-app" }' });

        await expect(inferred(packing(outputPath), workspace.root, 'apps/web/manifest.json')).resolves.toHaveProperty('targets.pack.outputs', [archive]);
    });

    it.for([
        { case: 'the project states production inputs', namedInputs: { default: ['{projectRoot}/**/*'], production: ['{projectRoot}/src/**'] }, input: 'production' },
        { case: 'no production inputs are stated', namedInputs: { default: ['{projectRoot}/**/*'] }, input: 'default' },
    ])('hashes $input inputs of the project alone where $case', async ({ namedInputs, input }, { workspace }) => {
        workspace.write({ 'apps/web/project.json': Formatter.formatJson({ name: 'web', namedInputs }) });

        const web = await inferred(packing('dist'), workspace.root, 'apps/web/manifest.json');

        expect(web?.targets?.['pack']?.inputs?.filter(Predicate.isString)).toStrictEqual([input]);
    });
});

describe('codegen target', () => {
    const generating = Plugin({
        name: 'generating',
        module: import.meta.url,
        glob: 'libs/*/package.json',
        options: Schema.Struct({}),
        nodes: (_missed, context) =>
            Effect.fnUntraced(function* (file: string) {
                const root = dirname(file);
                const generated = yield* context.codegenModuleAt(root).pipe(
                    Option.toArray,
                    Effect.forEach((generator) => context.codegen({ root, ...generator })),
                );
                const read = { name: 'read', target: { executor: 'nx:noop', dependsOn: ['codegen', '^codegen'], inputs: ['default'] } };
                return { sources: [file, posix.join(root, 'codegen.ts'), ...generated.flatMap(({ sources }) => sources)], projects: { [root]: { targets: [read, ...generated.map(({ row }) => row)] } } };
            }),
    });
    const flake = {
        'package.json': '{ "name": "repo", "private": true, "type": "module", "workspaces": ["libs/*"] }',
        'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
        'flake.lock': '{}',
        'flake.nix': '{ outputs = _: { tables = import ./libs/lib/tables.nix; other = import ./nix/unread.nix; }; }\n',
        'libs/lib/tables.nix': '{ patch = ../../patches/tables.patch; }\n',
        'nix/unread.nix': '{ }\n',
        'patches/tables.patch': '--- a\n',
        'libs/lib/package.json': '{ "name": "lib", "type": "module" }',
        'libs/lib/names.ts': 'export const names = 1;\n',
        'libs/lib/config.ts': "export { names } from './names.ts';\n",
        'libs/lib/format.ts': 'export const format = String;\n',
        'libs/lib/unread.ts': 'export const unread = 1;\n',
    };
    const writing = (output: string) => `import { Effect } from 'effect';\nexport default { '${output}': { make: () => Effect.succeed('a') } };\n`;

    it.for([
        { source: 'a module and what it imports', sources: "{ config: { file: 'config.ts' } }", read: ['libs/lib/config.ts', 'libs/lib/names.ts'] },
        { source: 'the inputs of one flake package', sources: "{ tables: { package: 'tables', inputs: ['{workspaceRoot}/flake.*', '{projectRoot}/*.nix', '{workspaceRoot}/patches/tables.patch'] } }", read: ['flake.lock', 'flake.nix', 'libs/lib/tables.nix', 'patches/tables.patch'] },
        { source: 'the files of another project', sources: "{ other: { project: 'other' } }", read: ['libs/other/notes.md', 'libs/other/package.json'] },
    ])('hashes its module closure and $source, and no file neither reads', async ({ sources, read }, { workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('effect/package.json'))
            .write({
                ...flake,
                'libs/lib/codegen.ts': `import { Effect } from 'effect';\nimport { format } from './format.ts';\nexport default { generated: { sources: ${sources}, make: () => Effect.succeed({ 'a.ts': format(1) }) } };\n`,
                'libs/other/package.json': '{ "name": "other" }',
                'libs/other/notes.md': '# other\n',
            })
            .graph(generating);

        const { files, external } = await workspace.planned({ graph, project: 'lib', target: 'codegen' });

        expect(files.filter((path) => !path.startsWith('node_modules/') && !isAbsolute(path)).toSorted()).toStrictEqual([...read, 'libs/lib/codegen.ts', 'libs/lib/format.ts', 'nx.json'].toSorted());
        expect(external).toContain('npm:effect');
        expect(Workspace.outputs({ graph, project: 'lib', target: 'codegen' })).toStrictEqual(['libs/lib/generated']);
    });

    it('writes an output opening with an Nx token at the path it names', async ({ workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('effect/package.json'))
            .write({ ...flake, 'libs/lib/codegen.ts': writing('{workspaceRoot}/out/{projectName}/a.txt') })
            .graph(generating);

        expect(Workspace.outputs({ graph, project: 'lib', target: 'codegen' })).toStrictEqual(['out/lib/a.txt']);
    });

    it('names the outputs of an edited generator within one process', async ({ workspace }) => {
        const first = await workspace
            .install(import.meta.resolve('effect/package.json'))
            .write({ ...flake, 'libs/lib/codegen.ts': writing('a.txt') })
            .graph(generating);
        const second = await workspace.write({ 'libs/lib/codegen.ts': writing('b.txt') }).graph(generating);

        expect([first, second].map((graph) => Workspace.outputs({ graph, project: 'lib', target: 'codegen' }))).toStrictEqual([['libs/lib/a.txt'], ['libs/lib/b.txt']]);
    });

    it.for([
        { fault: 'an output that is a glob', module: writing('logs/*.log'), message: 'in place of logs/*.log' },
        { fault: 'no output', module: 'export default {};\n', message: 'at least one output' },
        { fault: 'a source of no kind', module: "export default { dist: { source: { packge: 'tables' } } };\n", message: 'packge' },
    ])('refuses the graph where a generator names $fault', async ({ module, message }, { workspace }) => {
        workspace.install(import.meta.resolve('effect/package.json')).write({ ...flake, 'libs/lib/codegen.ts': module });

        await expect(workspace.graph(generating)).rejects.toThrow(message);
    });

    it.for([
        { os: [process.platform], isKept: false },
        { os: [`!${process.platform}`], isKept: true },
    ])('holds each generator behind a reader, the nearer on $os as a row this system ends: $isKept', async ({ os, isKept }, { workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('effect/package.json'))
            .write({
                ...flake,
                'libs/near/project.json': '{ "name": "near", "implicitDependencies": ["lib"] }',
                'libs/near/package.json': '{ "name": "near" }',
                'libs/lib/project.json': '{ "name": "lib", "implicitDependencies": ["far"] }',
                'libs/lib/package.json': Formatter.formatJson({ name: 'lib', type: 'module', os }),
                'libs/lib/codegen.ts': writing('a.txt'),
                'libs/far/package.json': '{ "name": "far", "type": "module" }',
                'libs/far/codegen.ts': writing('b.txt'),
            })
            .graph(generating);

        const generator = graph.nodes['lib']?.data.targets?.['codegen'];

        expect([Object.keys(workspace.context({ graph, project: 'near', target: 'read' }).taskGraph?.tasks ?? {}).toSorted(), generator?.cache === false && generator.inputs?.length === 0]).toStrictEqual([['far:codegen', 'lib:codegen', 'near:read'], isKept]);
    });
});
