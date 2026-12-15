import { existsSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { join } from 'node:path';
import { env } from 'node:process';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-vite';
import { refused } from '@rasm/testing-nx/refused';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = { vite: '8.0.0', forwarded: '1.0.0', unread: '1.0.0' } as const;
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, { versions = INSTALLED, variables = {} }: { readonly versions?: Record.ReadonlyRecord<string, string>; readonly variables?: Record.ReadonlyRecord<string, string> } = {}) =>
    workspace.hashed({ graph: { ...graph, externalNodes: Record.fromEntries(Record.toEntries(versions).map(([name, version]) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }])) }, project: 'web', target: 'build' }, { ...env, ...variables });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json'));
    workspace.write({
        'package.json': '{"name":"repo","type":"module","workspaces":["apps/*","libs/*"]}',
        'package-lock.json': '{}',
        'nx.json': '{"namedInputs":{"default":["{projectRoot}/**/*"],"production":["default","!{projectRoot}/**/*.spec.ts"]}}',
        'tsconfig.base.json': '{"compilerOptions":{"target":"es2022"}}',
        'tsconfig.shared.json': '{"extends":"./tsconfig.base.json","compilerOptions":{"jsx":"react-jsx"}}',
        '.gitignore': '.env*\n',
        'docs/guide.md': '# Guide\n',
        'tools/vite/base.ts': "export const outDir = 'dist';\nexport { forwarded } from 'forwarded';\n",
        'libs/plugin/package.json': '{"name":"plugin","type":"module","exports":"./index.js"}',
        'libs/plugin/index.js': "export const named = 'plugin';\n",
        'node_modules/forwarded/package.json': '{"name":"forwarded","type":"module","exports":"./index.js"}',
        'node_modules/forwarded/index.js': 'export const forwarded = 1;\n',
        'apps/web/package.json': '{"name":"web","type":"module"}',
        'apps/web/tsconfig.json': '{"extends":"../../tsconfig.shared.json","compilerOptions":{"noEmit":true}}',
        'apps/web/index.html': '<!doctype html>\n',
        'apps/web/main.ts': 'export {};\n',
        'apps/web/main.spec.ts': 'export {};\n',
        'apps/web/vite.config.ts': "import { named } from 'plugin';\nimport { outDir } from '../../tools/vite/base.ts';\n\nexport default { build: { outDir }, plugins: [{ name: named }] };\n",
    });
    symlinkSync(join(workspace.root, 'libs/plugin'), join(workspace.root, 'node_modules/plugin'), 'dir');
});

describe('what build hashes', () => {
    it.for([
        { case: 'project source file', edit: { 'apps/web/main.ts': 'export const changed = 1;\n' }, changes: true },
        { case: 'project spec file production input leaves out', edit: { 'apps/web/main.spec.ts': 'export const changed = 1;\n' }, changes: false },
        { case: 'workspace file config imports from outside project', edit: { 'tools/vite/base.ts': "export const outDir = 'dist';\nexport const unused = 1;\n" }, changes: true },
        { case: 'compilerOptions of tsconfig outside project extends chain reaches', edit: { 'tsconfig.shared.json': '{"extends":"./tsconfig.base.json","compilerOptions":{"jsx":"preserve"}}' }, changes: true },
        { case: 'include list of tsconfig, which vite build never reads', edit: { 'tsconfig.shared.json': '{"extends":"./tsconfig.base.json","compilerOptions":{"jsx":"react-jsx"},"include":["src"]}' }, changes: false },
        { case: 'gitignored dotenv file of envDir', edit: { 'apps/web/.env.production.local': 'VITE_API=https://two.test\n' }, changes: true },
    ])('hashes again after edit to $case: $changes', async ({ edit, changes }, { workspace }) => {
        const before = await hashed(workspace, await workspace.graph(plugin));

        const after = await hashed(workspace, await workspace.write(edit).graph(plugin));

        expect(before !== after).toBe(changes);
    });

    it('hashes config of root project again after edit to module it imports from inside folder of another project', async ({ workspace }) => {
        workspace.write({
            'package.json': '{"name":"web","type":"module","workspaces":["apps/*","libs/*"],"nx":{}}',
            '.gitignore': '.env*\ntmp\n',
            'apps/web/package.json': '{"name":"app","type":"module"}',
            'index.html': '<!doctype html>\n',
            'vite.config.ts': "import { named } from './libs/plugin/index.js';\n\nexport default { plugins: [{ name: named }] };\n",
        });
        const before = await hashed(workspace, await workspace.graph(plugin));

        const after = await hashed(workspace, await workspace.write({ 'libs/plugin/index.js': "export const named = 'plugin';\nexport const unused = 1;\n" }).graph(plugin));

        expect(after).not.toBe(before);
    });

    it.for([
        { moved: 'vite', changes: true },
        { moved: 'forwarded', changes: true },
        { moved: 'unread', changes: false },
    ])('hashes again after a new release of the installed package $moved: $changes', async ({ moved, changes }, { workspace }) => {
        const graph = await workspace.graph(plugin);

        const [before, after] = await Promise.all([hashed(workspace, graph), hashed(workspace, graph, { versions: { ...INSTALLED, [moved]: '9.0.0' } })]);

        expect(before !== after).toBe(changes);
    });

    it.for([
        { case: 'variable under custom envPrefix', variable: 'PUBLIC_API', changes: true },
        { case: 'variable outside envPrefix', variable: 'API', changes: false },
    ])('hashes again after change to $case via native env inputs: $changes', async ({ variable, changes }, { workspace }) => {
        workspace.write({ 'apps/web/vite.config.ts': "export default { envPrefix: 'PUBLIC_' };\n" });
        vi.stubEnv(variable, 'https://one.test');
        const beforeGraph = await workspace.graph(plugin);
        const before = await hashed(workspace, beforeGraph, { variables: { [variable]: 'https://one.test' } });
        vi.stubEnv(variable, 'https://two.test');
        const afterGraph = await workspace.graph(plugin);
        const after = await hashed(workspace, afterGraph, { variables: { [variable]: 'https://two.test' } });

        expect(before !== after).toBe(changes);
    });

    it('declares native env inputs for envPrefix variables with zero runtime subprocesses', async ({ workspace }) => {
        vi.stubEnv('PUBLIC_API', 'https://one.test');
        vi.stubEnv('VITE_MODE', 'edge');
        const graph = await workspace.write({ 'apps/web/vite.config.ts': "export default { envPrefix: ['VITE_', 'PUBLIC_'] };\n" }).graph(plugin);
        const inputs = graph.nodes['web']?.data.targets?.['build']?.inputs ?? [];

        expect({
            envs: inputs.flatMap((input) => (typeof input === 'object' && 'env' in input ? [input.env] : [])),
            runtimes: inputs.flatMap((input) => (typeof input === 'object' && 'runtime' in input ? [input.runtime] : [])),
        }).toStrictEqual({ envs: ['PUBLIC_API', 'VITE_MODE', 'NODE_ENV'], runtimes: [] });
    });

    it('builds after the build of each dependency and never after its storybook build', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/web/package.json': '{"name":"web","type":"module","nx":{"implicitDependencies":["shared"]}}',
                'libs/shared/package.json': '{"name":"shared","type":"module","nx":{"targets":{"build":{"executor":"nx:noop"},"build-storybook":{"executor":"nx:noop"}}}}',
            })
            .graph(plugin);

        const { dependencies } = Workspace.taskGraph({ graph, projects: ['web'], targets: ['build'] });

        expect(dependencies['web:build']?.map(({ id }) => id).toSorted()).toStrictEqual(['shared:build']);
    });
});

describe('resolving the config across graph passes', () => {
    it('refuses a config that throws in build mode, naming the config and the reason', async ({ workspace }) => {
        const graphed = workspace.write({ 'apps/web/vite.config.ts': "throw new Error('config refused');\n" }).graph(plugin);

        await expect(graphed).rejects.toSatisfy(refused(/apps\/web\/vite\.config\.ts[\s\S]*config refused/u));
    });

    it("never lets one config's env writes reach another config or the process inferring them", async ({ workspace }) => {
        const before = { ...env };
        const graph = await workspace
            .write({
                'apps/early/package.json': '{"name":"early","type":"module"}',
                'apps/early/index.html': '<!doctype html>\n',
                'apps/early/vite.config.ts': "process.env.VITE_OUT = 'leaked';\n\nexport default {};\n",
                'apps/late/package.json': '{"name":"late","type":"module"}',
                'apps/late/index.html': '<!doctype html>\n',
                'apps/late/vite.config.ts': "export default { build: { outDir: process.env.VITE_OUT ?? 'dist' } };\n",
            })
            .graph(plugin);

        expect({ outputs: graph.nodes['late']?.data.targets?.['build']?.outputs, written: env['VITE_OUT'], mode: env['NODE_ENV'] }).toStrictEqual({ outputs: ['{workspaceRoot}/apps/late/dist'], written: undefined, mode: before['NODE_ENV'] });
    });

    it('loads the config once while edits reach no file it loads, and again with the new value after one does', async ({ workspace, onTestFinished }) => {
        const counter = `${workspace.root}.loads`;
        onTestFinished(() => rmSync(counter, { force: true }));
        const loads = () => (existsSync(counter) ? readFileSync(counter, 'utf-8').length : 0);
        await workspace.write({ 'apps/web/vite.config.ts': `import { appendFileSync } from 'node:fs';\nimport { outDir } from '../../tools/vite/base.ts';\n\nappendFileSync(${Schema.encodeSync(Json)(counter)}, 'x');\n\nexport default { build: { outDir } };\n` }).graph(plugin);

        await workspace.write({ 'docs/guide.md': '# Guide\n\nMore.\n', 'apps/web/main.ts': 'export const changed = 1;\n' }).graph(plugin);
        const reused = loads();
        const graph = await workspace.write({ 'tools/vite/base.ts': "export const outDir = 'out';\n" }).graph(plugin);

        expect({ reused, reloaded: loads(), outputs: graph.nodes['web']?.data.targets?.['build']?.outputs }).toStrictEqual({ reused: 1, reloaded: 2, outputs: ['{workspaceRoot}/apps/web/out'] });
    });
});
