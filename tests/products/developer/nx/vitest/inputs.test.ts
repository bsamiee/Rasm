import { readFileSync, rmSync, symlinkSync } from 'node:fs';
import { dirname, join } from 'node:path';
import type { CreateNodes, ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-vitest';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { installVitest } from '#/installed';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"repo","type":"module","workspaces":["libs/*","packages/*"]}' };
const LIB = { ...ROOT, 'libs/lib/package.json': '{"name":"lib","type":"module"}' };
const LOADS = 'tmp/loads';

// --- [OPERATIONS] ----------------------------------------------------------------------

const counted = (up: string) => `import { appendFileSync } from 'node:fs';\n\nappendFileSync(new URL('${up}/${LOADS}', import.meta.url), '+');\n\n`;

const loads = (root: string) => readFileSync(join(root, LOADS), 'utf-8').length;

const targets = (graph: ProjectGraph) => Record.fromEntries(Record.values(graph.nodes).map(({ name, data }) => [name, data.targets]));

const external = (graph: ProjectGraph): ProjectGraph => ({ ...graph, externalNodes: Record.fromEntries(['vitest', 'vite'].map((name) => [`npm:${name}`, { type: 'npm' as const, name: `npm:${name}`, data: { packageName: name, version: '5.0.0', hash: `${name}@5.0.0` } }])) });

const hashed = (workspace: Workspace, graph: ProjectGraph, project: string) => workspace.planned({ graph: external(graph), project, target: 'test' }).then(({ files }) => files);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installVitest(workspace);
});

describe('test inference reused across graph runs', () => {
    it.for([
        {
            case: 'module config imports starts naming setup file',
            before: { 'tools/setup.mts': '', 'shared/settings.ts': 'export const setupFiles: string[] = [];\n', 'libs/lib/vitest.config.ts': "import { setupFiles } from '../../shared/settings.ts';\n\nexport default { test: { setupFiles } };\n" },
            files: { 'shared/settings.ts': "export const setupFiles = ['../../tools/setup.mts'];\n" },
        },
        {
            case: 'manifest joins workspace root config lists projects from',
            before: {
                'vitest.config.ts':
                    "import { globSync, readFileSync } from 'node:fs';\nimport { dirname } from 'node:path';\n\nexport default { test: { projects: globSync('packages/*/package.json', { cwd: import.meta.dirname }).map((file) => ({ test: { name: JSON.parse(readFileSync(new URL(file, import.meta.url), 'utf-8')).name, root: dirname(file) } })) } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
            },
            files: { 'packages/b/package.json': '{"name":"b","type":"module"}' },
        },
        { case: 'project.json joins folder of config that held no project', before: { 'tools/a/vitest.config.ts': 'export default {};\n' }, files: { 'tools/a/project.json': '{"name":"a"}' } },
    ])('infers from warm cache what cold read infers after $case', async ({ before, files }, { workspace }) => {
        workspace.write({ ...LIB, ...before });
        const initial = targets(await workspace.graph(plugin));

        const warm = targets(await workspace.write(files).graph(plugin));
        rmSync(NxWorkspace.dataDirectory(workspace.root, 'rasm-nx-vitest.hash'));
        const cold = targets(await workspace.graph(plugin));

        expect(cold).not.toStrictEqual(initial);
        expect(warm).toStrictEqual(cold);
    });

    it('reuses the inferred targets of a root configuration while unrelated member manifests or notes change', async ({ workspace }) => {
        await workspace
            .write({
                ...LIB,
                [LOADS]: '',
                'vitest.config.ts': `${counted('.')}export default { test: { projects: ['packages/*'] } };\n`,
                'packages/a/package.json': '{"name":"a","type":"module"}',
            })
            .graph(plugin);

        expect(loads(workspace.root)).toBeGreaterThan(0);

        const graph = await workspace.write({ [LOADS]: '', 'packages/a/notes.md': '# a\n', 'libs/lib/package.json': '{"name":"lib","type":"module","description":"edited"}' }).graph(plugin);

        expect([loads(workspace.root), graph.nodes['a']?.data.targets?.['test']?.options]).toStrictEqual([0, { config: 'vitest.config.ts', projects: ['a'] }]);
    });

    it('describes a configuration again after a source of a linked workspace package it imports changes', async ({ workspace }) => {
        workspace.write({
            ...LIB,
            [LOADS]: '',
            'libs/helper/package.json': '{"name":"helper","type":"module","exports":"./index.js"}',
            'libs/helper/index.js': "export const include = ['*.test.ts'];\n",
            'libs/lib/vitest.config.ts': `import { include } from 'helper';\n${counted('../..')}export default { test: { include } };\n`,
        });
        symlinkSync(join(workspace.root, 'libs/helper'), join(workspace.root, 'node_modules/helper'), 'dir');
        await workspace.graph(plugin);

        const graph = await workspace.write({ [LOADS]: '', 'libs/helper/index.js': "export const include = ['*.spec.ts'];\n" }).graph(plugin);

        expect([loads(workspace.root), graph.nodes['lib']?.data.targets?.['test']?.inputs]).toStrictEqual([1, expect.arrayContaining(['{workspaceRoot}/libs/helper/index.js'])]);
    });

    it('invalidates warm cache when a benchmark file is added or removed, and stays warm when its contents change', async ({ workspace }) => {
        const initial = await workspace
            .write({
                ...LIB,
                [LOADS]: '',
                'libs/lib/vitest.config.ts': `${counted('../..')}export default {};\n`,
            })
            .graph(plugin);

        expect(initial.nodes['lib']?.data.targets?.['bench']).toBeUndefined();

        const added = await workspace.write({ [LOADS]: '', 'libs/lib/fast.bench.ts': 'export {};\n' }).graph(plugin);
        const loadsOnAdd = loads(workspace.root);

        const edited = await workspace.write({ [LOADS]: '', 'libs/lib/fast.bench.ts': 'export const updated = 1;\n' }).graph(plugin);
        const loadsOnEdit = loads(workspace.root);

        const removed = await workspace
            .write({ [LOADS]: '' })
            .remove('libs/lib/fast.bench.ts')
            .graph(plugin);
        const loadsOnRemove = loads(workspace.root);

        expect({
            added: added.nodes['lib']?.data.targets?.['bench'] !== undefined,
            loadsOnAdd,
            edited: edited.nodes['lib']?.data.targets?.['bench'] !== undefined,
            loadsOnEdit,
            removed: removed.nodes['lib']?.data.targets?.['bench'] !== undefined,
            loadsOnRemove,
        }).toStrictEqual({
            added: true,
            loadsOnAdd: 1,
            edited: true,
            loadsOnEdit: 0,
            removed: false,
            loadsOnRemove: 1,
        });
    });
});

describe('test hashes the files a run loads outside its project', () => {
    it.for([
        { case: 'globalSetup string', config: "export default { test: { globalSetup: '../../tools/vitest/global.mts' } };\n", loaded: 'tools/vitest/global.mts' },
        { case: 'setup file under authored root above project', config: "export default { root: '..', test: { setupFiles: ['../tools/vitest/setup.mts'] } };\n", loaded: 'tools/vitest/setup.mts' },
        { case: 'file forceRerunTriggers names beyond Vitest defaults', config: "export default { test: { forceRerunTriggers: ['**/shared/schema.json'] } };\n", loaded: 'shared/schema.json' },
        { case: 'file of own folder forceRerunTriggers names and default named input leaves out', config: 'export default { test: { forceRerunTriggers: [`${import.meta.dirname}/schema.json`] } };\n', loaded: 'libs/lib/schema.json' },
        { case: 'tsconfig setup file compiles under', config: "export default { test: { setupFiles: ['../../tools/vitest/setup.mts'] } };\n", loaded: 'tools/tsconfig.json' },
        { case: 'test under authored root outside project', config: "export default { root: '../../suite' };\n", loaded: 'suite/a.test.ts' },
    ])('hashes $case', async ({ config, loaded }, { workspace }) => {
        const graph = await workspace
            .write({
                ...LIB,
                'nx.json': '{"namedInputs":{"default":["{projectRoot}/**/*","!{projectRoot}/schema.json"]}}',
                'libs/lib/schema.json': '{}',
                'tools/vitest/setup.mts': '',
                'tools/vitest/global.mts': '',
                'tools/vitest/unused.mts': '',
                'tools/tsconfig.json': '{"compilerOptions":{}}',
                'shared/schema.json': '{}',
                'suite/a.test.ts': '',
                'suite/README.md': '# suite\n',
                'libs/lib/vitest.config.ts': config,
            })
            .graph(plugin);
        const files = await hashed(workspace, graph, 'lib');

        expect([files.includes(loaded), files.includes('tools/vitest/unused.mts'), files.includes('suite/README.md')]).toStrictEqual([true, false, false]);
    });

    it('hashes for configuration of root project module it imports from inside folder of another project', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...LIB,
                'package.json': '{"name":"repo","type":"module","workspaces":["libs/*"],"nx":{}}',
                'libs/lib/unused.mts': '',
                'libs/lib/settings.ts': "export const include = ['*.test.ts'];\n",
                'vitest.config.ts': "import { include } from './libs/lib/settings.ts';\n\nexport default { test: { include } };\n",
            })
            .graph(plugin);
        const files = await hashed(workspace, graph, 'repo');

        expect([files.includes('libs/lib/settings.ts'), files.includes('libs/lib/unused.mts')]).toStrictEqual([true, false]);
    });

    it('hashes for configuration of project holding another project setup file inside folder of that project', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...LIB,
                'libs/lib/sub/project.json': '{"name":"sub"}',
                'libs/lib/sub/setup.mts': '',
                'libs/lib/sub/unused.mts': '',
                'libs/lib/vitest.config.ts': "export default { test: { setupFiles: ['./sub/setup.mts'] } };\n",
            })
            .graph(plugin);
        const files = await hashed(workspace, graph, 'lib');

        expect([files.includes('libs/lib/sub/setup.mts'), files.includes('libs/lib/sub/unused.mts')]).toStrictEqual([true, false]);
    });

    it('hashes the module a configuration imports, in the folder of one of its suites, for the suite nested in it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...LIB,
                'libs/lib/sub/project.json': '{"name":"sub"}',
                'libs/lib/settings.ts': "export const projects = ['.', 'sub'].map((root) => ({ test: { name: root, root } }));\n",
                'libs/lib/vitest.config.ts': "import { projects } from './settings.ts';\n\nexport default { test: { projects } };\n",
            })
            .graph(plugin);

        await expect(hashed(workspace, graph, 'sub')).resolves.toContain('libs/lib/settings.ts');
    });

    it('hashes the test files of a listed project rooted below its owner, in a folder where another plugin infers a project', async ({ workspace }) => {
        const nodes = plugin.createNodes?.[1];
        const crated: CreateNodes<Parameters<NonNullable<typeof nodes>>[1]> = [
            '**/Cargo.toml',
            async (files, options, context) => [...(nodes === undefined ? [] : await nodes(['libs/lib/vitest.config.ts'], options, context)), ...files.map((file) => [file, { projects: { [dirname(file)]: { root: dirname(file), name: 'crate' } } }] as const)],
        ];
        const graph = await workspace
            .write({
                ...LIB,
                'libs/lib/crate/Cargo.toml': '[package]\nname = "crate"\n',
                'libs/lib/crate/a.test.ts': '',
                'libs/lib/vitest.config.ts': "export default { test: { projects: [{ test: { name: 'crate', root: './crate' } }] } };\n",
            })
            .graph({ createNodes: crated });
        const owners = Record.values(graph.nodes).flatMap(({ name, data }) => (data.targets?.['test'] === undefined ? [] : [name]));
        const files = await Promise.all(owners.map((owner) => hashed(workspace, graph, owner)));

        expect({ owners, hashed: files.map((each) => each.includes('libs/lib/crate/a.test.ts')) }).toStrictEqual({ owners: ['lib'], hashed: [true] });
    });

    it('hashes the modules a config loads from a linked workspace package and no other file of that package', async ({ workspace }) => {
        workspace.write({
            ...LIB,
            'libs/helper/package.json': '{"name":"helper","type":"module","exports":{"./settings":"./settings.js"}}',
            'libs/helper/settings.js': "export { include } from './include.js';\n",
            'libs/helper/include.js': "export const include = ['*.test.ts'];\n",
            'libs/helper/unused.js': 'export const unused = true;\n',
            'libs/lib/vitest.config.ts': "import { include } from 'helper/settings';\n\nexport default { test: { include } };\n",
        });
        symlinkSync(join(workspace.root, 'libs/helper'), join(workspace.root, 'node_modules/helper'), 'dir');
        const graph = await workspace.graph(plugin);
        const files = await hashed(workspace, graph, 'lib');

        expect(['libs/helper/settings.js', 'libs/helper/include.js', 'libs/helper/unused.js'].map((at) => files.includes(at))).toStrictEqual([true, true, false]);
    });

    it('plans a suite of a configuration whose triggers and reports name files outside the workspace, with an input or output for neither', async ({ workspace }) => {
        const graph = await workspace.write({ ...LIB, 'libs/lib/vitest.config.ts': "export default { test: { forceRerunTriggers: ['/etc/hosts'], reporters: [['junit', { outputFile: '../../../report.xml' }]] } };\n" }).graph(plugin);

        await expect(hashed(workspace, graph, 'lib')).resolves.toContain('libs/lib/vitest.config.ts');
        expect(Workspace.outputs({ graph, project: 'lib', target: 'test' })).toStrictEqual(['libs/lib/.vitest/attachments']);
    });

    it('leaves out of a suite the module a plugin of another suite loads from inside that suite', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...ROOT,
                'vitest.config.ts': "export default { test: { projects: [{ test: { name: 'a', root: 'packages/a' } }, { test: { name: 'b', root: 'packages/b' }, plugins: [{ name: 'loads', config: async () => { await import('./packages/b/loaded.ts'); } }] }] } };\n",
                'packages/a/package.json': '{"name":"a","type":"module"}',
                'packages/b/package.json': '{"name":"b","type":"module"}',
                'packages/b/loaded.ts': 'export {};\n',
            })
            .graph(plugin);

        const [a, b] = await Promise.all([hashed(workspace, graph, 'a'), hashed(workspace, graph, 'b')]);

        expect([a.includes('vitest.config.ts'), a.includes('packages/b/loaded.ts'), b.includes('packages/b/loaded.ts')]).toStrictEqual([true, false, true]);
    });
});

describe('test hashes the output files of the codegen tasks it depends on', () => {
    it('changes hash after editing JSON codegen target writes', async ({ workspace }) => {
        const before = await workspace
            .write({
                ...ROOT,
                '.gitignore': 'generated\n',
                'libs/lib/package.json': '{"name":"lib","type":"module","nx":{"targets":{"codegen":{"command":"echo","outputs":["{projectRoot}/generated"]}}}}',
                'libs/lib/generated/data.json': '{"rows":1}\n',
                'libs/lib/vitest.config.ts': 'export default {};\n',
            })
            .graph(plugin);
        const first = await workspace.hashed({ graph: external(before), project: 'lib', target: 'test' });

        const after = await workspace.write({ 'libs/lib/generated/data.json': '{"rows":2}\n' }).graph(plugin);

        await expect(workspace.hashed({ graph: external(after), project: 'lib', target: 'test' })).resolves.not.toBe(first);
    });
});
