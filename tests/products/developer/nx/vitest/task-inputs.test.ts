import { existsSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { dirname, join } from 'node:path';
import type { CreateNodes, ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-vitest';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect } from 'vitest';
import { test } from '#/vitest-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const targets = ({ nodes }: ProjectGraph) => Record.map(nodes, ({ data }) => data.targets);

// --- [FIXTURES] ------------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*", "packages/*"] }' };
const LIB = { ...ROOT, 'libs/lib/package.json': '{ "name": "lib", "type": "module" }' };

const it = test.extend('counter', ({ scratch }) => {
    const file = join(scratch('vitest-config-'), 'loads');
    return { source: `import { appendFileSync } from 'node:fs';\n\nappendFileSync(${Formatter.formatJson(file)}, '+');\n\n`, loads: () => (existsSync(file) ? readFileSync(file, 'utf-8').length : 0) };
});
const released = (graph: ProjectGraph): ProjectGraph => ({ ...graph, externalNodes: Record.fromEntries(['vitest', 'vite'].map((name) => [`npm:${name}`, { type: 'npm' as const, name: `npm:${name}`, data: { packageName: name, version: '5.0.0', hash: `${name}@5.0.0` } }])) });
const planned = (workspace: Workspace, graph: ProjectGraph, project: string) => workspace.planned({ graph: released(graph), project, target: 'test' }).then(({ files }) => files);

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    {
        edit: 'a module the config imports starting to name a setup file',
        before: { 'tools/setup.mts': '', 'shared/settings.ts': 'export const setupFiles: string[] = [];\n', 'libs/lib/vitest.config.ts': "import { setupFiles } from '../../shared/settings.ts';\n\nexport default { test: { setupFiles } };\n" },
        files: { 'shared/settings.ts': "export const setupFiles = ['../../tools/setup.mts'];\n" },
    },
    {
        edit: 'a manifest joining the workspace a root config lists projects from',
        before: {
            'vitest.config.ts':
                "import { globSync, readFileSync } from 'node:fs';\nimport { dirname } from 'node:path';\n\nexport default { test: { projects: globSync('packages/*/package.json', { cwd: import.meta.dirname }).map((file) => ({ test: { name: JSON.parse(readFileSync(new URL(file, import.meta.url), 'utf-8')).name, root: dirname(file) } })) } };\n",
            'packages/a/package.json': '{ "name": "a", "type": "module" }',
        },
        files: { 'packages/b/package.json': '{ "name": "b", "type": "module" }' },
    },
    { edit: 'a project.json joining the folder of a config that held no project', before: { 'tools/a/vitest.config.ts': 'export default {};\n' }, files: { 'tools/a/project.json': '{ "name": "a" }' } },
])('infers from its cache what a cold read infers after $edit', async ({ before, files }, { workspace }) => {
    const initial = targets(await workspace.write({ ...LIB, ...before }).graph(plugin));

    const warm = targets(await workspace.write(files).graph(plugin));
    rmSync(NxWorkspace.dataDirectory(workspace.root, `${NxWorkspace.slug(plugin.name)}.hash`));
    const cold = targets(await workspace.graph(plugin));

    expect(cold).not.toStrictEqual(initial);
    expect(warm).toStrictEqual(cold);
});

it('reuses the targets of a root config while unrelated member manifests and notes change', async ({ workspace, counter }) => {
    await workspace.write({ ...LIB, 'vitest.config.ts': `${counter.source}export default { test: { projects: ['packages/*'] } };\n`, 'packages/a/package.json': '{ "name": "a", "type": "module" }' }).graph(plugin);
    const first = counter.loads();

    const graph = await workspace.write({ 'packages/a/notes.md': '# a\n', 'libs/lib/package.json': '{ "name": "lib", "type": "module", "description": "edited" }' }).graph(plugin);

    expect([first > 0, counter.loads(), graph.nodes['a']?.data.targets?.['test']?.options]).toStrictEqual([true, first, { config: 'vitest.config.ts', projects: ['a'] }]);
});

it('loads a config again after a source of a linked workspace package it imports changes', async ({ workspace, counter }) => {
    workspace.write({ ...LIB, 'libs/helper/package.json': '{ "name": "helper", "type": "module", "exports": "./index.js" }', 'libs/helper/index.js': "export const include = ['*.test.ts'];\n", 'libs/lib/vitest.config.ts': `import { include } from 'helper';\n${counter.source}export default { test: { include } };\n` });
    symlinkSync(join(workspace.root, 'libs/helper'), join(workspace.root, 'node_modules/helper'), 'dir');
    await workspace.graph(plugin);
    const first = counter.loads();

    await workspace.write({ 'libs/helper/index.js': "export const include = ['*.spec.ts'];\n" }).graph(plugin);

    expect([first, counter.loads()]).toStrictEqual([1, 2]);
});

it('loads the config again when a benchmark file comes or goes, and not when one changes', async ({ workspace, counter }) => {
    await workspace.write({ ...LIB, 'libs/lib/vitest.config.ts': `${counter.source}export default {};\n` }).graph(plugin);
    const step = async (files: Parameters<Workspace['write']>[0]) => {
        const before = counter.loads();
        const graph = await workspace.write(files).graph(plugin);
        return ['bench' in (graph.nodes['lib']?.data.targets ?? {}), counter.loads() - before];
    };

    const added = await step({ 'libs/lib/fast.bench.ts': 'export {};\n' });
    const edited = await step({ 'libs/lib/fast.bench.ts': 'export const updated = 1;\n' });
    const removed = await step({ 'libs/lib/fast.bench.ts': null });

    expect([added, edited, removed]).toStrictEqual([
        [true, 1],
        [true, 0],
        [false, 1],
    ]);
});

test.for([
    { loads: 'a globalSetup string', config: "export default { test: { globalSetup: '../../tools/vitest/global.mts' } };\n", loaded: 'tools/vitest/global.mts' },
    { loads: 'a setup file under an authored root above the project', config: "export default { root: '..', test: { setupFiles: ['../tools/vitest/setup.mts'] } };\n", loaded: 'tools/vitest/setup.mts' },
    { loads: 'a file forceRerunTriggers names beyond the Vitest defaults', config: "export default { test: { forceRerunTriggers: ['**/shared/schema.json'] } };\n", loaded: 'shared/schema.json' },
    { loads: 'a file of its own folder forceRerunTriggers names and the default named input leaves out', config: 'export default { test: { forceRerunTriggers: [import.meta.dirname + "/schema.json"] } };\n', loaded: 'libs/lib/schema.json' },
    { loads: 'the tsconfig a setup file compiles under', config: "export default { test: { setupFiles: ['../../tools/vitest/setup.mts'] } };\n", loaded: 'tools/tsconfig.json' },
    { loads: 'a test under an authored root outside the project', config: "export default { root: '../../suite' };\n", loaded: 'suite/a.test.ts' },
])('hashes $loads, and no neighbor the run never loads', async ({ config, loaded }, { workspace }) => {
    const graph = await workspace
        .write({
            ...LIB,
            'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*", "!{projectRoot}/schema.json"] } }',
            'libs/lib/schema.json': '{}',
            'tools/vitest/setup.mts': '',
            'tools/vitest/global.mts': '',
            'tools/vitest/unused.mts': '',
            'tools/tsconfig.json': '{ "compilerOptions": {} }',
            'shared/schema.json': '{}',
            'suite/a.test.ts': '',
            'suite/README.md': '# suite\n',
            'libs/lib/vitest.config.ts': config,
        })
        .graph(plugin);
    const files = await planned(workspace, graph, 'lib');

    expect([loaded, 'tools/vitest/unused.mts', 'suite/README.md'].map((file) => files.includes(file))).toStrictEqual([true, false, false]);
});

test.for([
    {
        owner: 'a root project importing a module from the folder of another project',
        project: 'repo',
        files: { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["libs/*"], "nx": {} }', 'libs/lib/settings.ts': "export const include = ['*.test.ts'];\n", 'libs/lib/unused.mts': '', 'vitest.config.ts': "import { include } from './libs/lib/settings.ts';\n\nexport default { test: { include } };\n" },
        loaded: 'libs/lib/settings.ts',
        unused: 'libs/lib/unused.mts',
    },
    {
        owner: 'a project naming a setup file in the folder of a project nested in it',
        project: 'lib',
        files: { 'libs/lib/sub/project.json': '{ "name": "sub" }', 'libs/lib/sub/setup.mts': '', 'libs/lib/sub/unused.mts': '', 'libs/lib/vitest.config.ts': "export default { test: { setupFiles: ['./sub/setup.mts'] } };\n" },
        loaded: 'libs/lib/sub/setup.mts',
        unused: 'libs/lib/sub/unused.mts',
    },
    {
        owner: 'a suite nested in the folder whose module the config imports',
        project: 'sub',
        files: {
            'libs/lib/sub/project.json': '{ "name": "sub" }',
            'libs/lib/unused.mts': '',
            'libs/lib/settings.ts': "export const projects = ['.', 'sub'].map((root) => ({ test: { name: root, root } }));\n",
            'libs/lib/vitest.config.ts': "import { projects } from './settings.ts';\n\nexport default { test: { projects } };\n",
        },
        loaded: 'libs/lib/settings.ts',
        unused: 'libs/lib/unused.mts',
    },
    {
        owner: 'a project loading modules of a linked workspace package',
        project: 'lib',
        files: {
            'libs/helper/package.json': '{ "name": "helper", "type": "module", "exports": { "./settings": "./settings.js" } }',
            'libs/helper/settings.js': "export { include } from './include.js';\n",
            'libs/helper/include.js': "export const include = ['*.test.ts'];\n",
            'libs/helper/unused.js': 'export const unused = true;\n',
            'libs/lib/vitest.config.ts': "import { include } from 'helper/settings';\n\nexport default { test: { include } };\n",
        },
        loaded: 'libs/helper/include.js',
        unused: 'libs/helper/unused.js',
    },
])('hashes for $owner the module it loads from another folder, and no other file there', async ({ project, files, loaded, unused }, { workspace }) => {
    workspace.write({ ...LIB, ...files });
    symlinkSync(join(workspace.root, 'libs/helper'), join(workspace.root, 'node_modules/helper'), 'dir');
    const hashed = await planned(workspace, await workspace.graph(plugin), project);

    expect([hashed.includes(loaded), hashed.includes(unused)]).toStrictEqual([true, false]);
});

test('hashes the test files of a listed project rooted below its owner, in a folder where another plugin infers a project', async ({ workspace }) => {
    const nodes = plugin.createNodes?.[1];
    const crated: CreateNodes<Parameters<NonNullable<typeof nodes>>[1]> = [
        '**/Cargo.toml',
        async (files, options, context) => [...(nodes === undefined ? [] : await nodes(['libs/lib/vitest.config.ts'], options, context)), ...files.map((file) => [file, { projects: { [dirname(file)]: { root: dirname(file), name: 'crate' } } }] as const)],
    ];
    const graph = await workspace.write({ ...LIB, 'libs/lib/crate/Cargo.toml': '[package]\nname = "crate"\n', 'libs/lib/crate/a.test.ts': '', 'libs/lib/vitest.config.ts': "export default { test: { projects: [{ test: { name: 'crate', root: './crate' } }] } };\n" }).graph({ createNodes: crated });
    const owners = Record.keys(Record.filter(graph.nodes, ({ data }) => 'test' in (data.targets ?? {})));
    const files = await planned(workspace, graph, 'lib');

    expect([owners, files.includes('libs/lib/crate/a.test.ts')]).toStrictEqual([['lib'], true]);
});

test('plans a suite whose triggers and reports name files outside the workspace with neither as input or output', async ({ workspace }) => {
    const graph = await workspace.write({ ...LIB, 'libs/lib/vitest.config.ts': "export default { test: { forceRerunTriggers: ['/etc/hosts'], reporters: [['junit', { outputFile: '../../../report.xml' }]] } };\n" }).graph(plugin);
    const files = await planned(workspace, graph, 'lib');

    expect([files.filter((file) => !file.startsWith('libs/lib/')), Workspace.outputs({ graph, project: 'lib', target: 'test' }).filter((output) => output.includes('report'))]).toStrictEqual([[], []]);
});

test('drops benchmark.include patterns that climb out of the workspace through inner parent segments', async ({ workspace }) => {
    const graph = await workspace.write({ ...LIB, 'libs/lib/vitest.config.ts': "export default { test: { benchmark: { include: ['sub/../../../../outside/*.bench.ts', 'perf/*.bench.ts'] } } };\n", 'libs/lib/perf/fast.bench.ts': '' }).graph(plugin);

    expect(graph.nodes['lib']?.data.targets?.['bench']?.inputs?.filter((input) => typeof input === 'string' && input.endsWith('.bench.ts'))).toStrictEqual(['{workspaceRoot}/libs/lib/perf/*.bench.ts']);
});

test('leaves out of a suite the module a plugin of another suite loads from inside that suite', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...ROOT,
            'vitest.config.ts': "export default { test: { projects: [{ test: { name: 'a', root: 'packages/a' } }, { test: { name: 'b', root: 'packages/b' }, plugins: [{ name: 'loads', config: async () => { await import('./packages/b/loaded.ts'); } }] }] } };\n",
            'packages/a/package.json': '{ "name": "a", "type": "module" }',
            'packages/b/package.json': '{ "name": "b", "type": "module" }',
            'packages/b/loaded.ts': 'export {};\n',
        })
        .graph(plugin);

    const [a, b] = await Promise.all([planned(workspace, graph, 'a'), planned(workspace, graph, 'b')]);

    expect([a.includes('vitest.config.ts'), a.includes('packages/b/loaded.ts'), b.includes('packages/b/loaded.ts')]).toStrictEqual([true, false, true]);
});

test('hashes the test apart after an edit to a file its codegen dependency writes', async ({ workspace }) => {
    const before = await workspace
        .write({
            ...ROOT,
            '.gitignore': 'generated\n',
            'libs/lib/package.json': '{ "name": "lib", "type": "module", "nx": { "targets": { "codegen": { "command": "echo", "outputs": ["{projectRoot}/generated"] } } } }',
            'libs/lib/generated/data.json': '{ "rows": 1 }\n',
            'libs/lib/vitest.config.ts': 'export default {};\n',
        })
        .graph(plugin);
    const first = await workspace.hashed({ graph: released(before), project: 'lib', target: 'test' });

    const after = await workspace.write({ 'libs/lib/generated/data.json': '{ "rows": 2 }\n' }).graph(plugin);

    await expect(workspace.hashed({ graph: released(after), project: 'lib', target: 'test' })).resolves.not.toBe(first);
});
