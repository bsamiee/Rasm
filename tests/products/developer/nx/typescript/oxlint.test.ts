import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { type TaskGraphExecutor, workspaceRoot } from '@nx/devkit';
import { getExecutorInformation } from '@nx/devkit/internal';
import plugin from '@rasm/nx-typescript';
import { build } from '@rasm/nx-typescript/executors/build/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { assert, describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIB = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '', 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/index.ts': 'export const value = 1;' };
const TYPESCRIPT = { 'npm:typescript': { type: 'npm', name: 'npm:typescript', data: { packageName: 'typescript', version: '7.0.0' } } } as const;
const PLUGINS = {
    'node_modules/eslint-plugin-x/package.json': '{"name":"eslint-plugin-x","type":"module","exports":"./index.js"}',
    'node_modules/eslint-plugin-x/index.js': 'export default { meta: { name: "x" }, rules: {} };\n',
    'node_modules/eslint-plugin-y/package.json': '{"name":"eslint-plugin-y","type":"module","exports":"./index.js"}',
    'node_modules/eslint-plugin-y/index.js': 'export default { meta: { name: "y" }, rules: {} };\n',
    'node_modules/eslint-plugin-z/package.json': '{"name":"eslint-plugin-z","type":"module","exports":"./index.js"}',
    'node_modules/eslint-plugin-z/index.js': 'export default { meta: { name: "z" }, rules: {} };\n',
};
const OXLINT = {
    'npm:oxlint': { type: 'npm', name: 'npm:oxlint', data: { packageName: 'oxlint', version: '1.0.0' } },
    'npm:eslint-plugin-x': { type: 'npm', name: 'npm:eslint-plugin-x', data: { packageName: 'eslint-plugin-x', version: '1.0.0' } },
    'npm:eslint-plugin-y': { type: 'npm', name: 'npm:eslint-plugin-y', data: { packageName: 'eslint-plugin-y', version: '1.0.0' } },
    'npm:eslint-plugin-z': { type: 'npm', name: 'npm:eslint-plugin-z', data: { packageName: 'eslint-plugin-z', version: '1.0.0' } },
} as const;
const OXLINT_PLUGIN_MANIFEST = NxWorkspace.findManifest('@nx/oxlint', join(workspaceRoot, 'package.json'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const oxlintPlugin = (): string => {
    assert(OXLINT_PLUGIN_MANIFEST !== undefined);
    return pathToFileURL(OXLINT_PLUGIN_MANIFEST).href;
};

const oxlintExecutor = (workspace: Workspace) => {
    const info = getExecutorInformation('@nx/oxlint', 'lint', workspace.root, {});
    const { batchImplementationFactory } = info;
    assert(batchImplementationFactory !== undefined);
    const rawBatch = batchImplementationFactory();
    return {
        single: info.implementationFactory(),
        async *batch(...args: Parameters<TaskGraphExecutor<object>>) {
            const output = await rawBatch(...args);
            yield* Symbol.asyncIterator in output ? output : Record.toEntries(output).map(([task, result]) => ({ task, result }));
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('check--oxlint hashes each configuration file and scoped JS plugin oxlint reads', () => {
    it.for([
        {
            case: 'extended config names plugin file beside itself',
            files: { '.oxlintrc.json': '{"extends":["./lint/base.json"]}', 'lint/base.json': '{"jsPlugins":["./local.mjs"]}', 'lint/local.mjs': 'export default { meta: { name: "local" }, rules: {} };\n' },
            printed: ['./local.mjs'],
            read: ['.oxlintrc.json', 'lint/base.json', 'lint/local.mjs'],
            packages: [],
        },
        { case: 'override names plugin package beside null plugin list', files: { '.oxlintrc.json': '{"jsPlugins":null,"overrides":[{"files":["**/*.ts"],"jsPlugins":["eslint-plugin-x"]}]}' }, printed: ['eslint-plugin-x'], read: ['.oxlintrc.json'], packages: ['npm:eslint-plugin-x'] },
        {
            case: 'JS config exports plugin package and extends config object naming another',
            files: { 'oxlint.config.mts': "export default { jsPlugins: ['eslint-plugin-y'], extends: [{ jsPlugins: ['eslint-plugin-z'] }] };\n" },
            printed: ['eslint-plugin-y', 'eslint-plugin-z'],
            read: ['oxlint.config.mts'],
            packages: ['npm:eslint-plugin-y', 'npm:eslint-plugin-z'],
        },
    ])('hashes every config file, plugin file, and plugin package oxlint --print-config resolves when $case', async ({ files, printed, read, packages }, { workspace }) => {
        workspace.install(Workspace.typescript, import.meta.resolve('oxlint/package.json')).write({ ...LIB, ...PLUGINS, 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/index.ts': 'export const value = 1;\n', ...files });
        const graph = await workspace.graph(plugin);

        const resolved = spawnSync(...workspace.spawned(join(workspace.root, 'node_modules/.bin/oxlint'), ['--print-config'], { encoding: 'utf-8' }));
        const { files: hashed, external } = await workspace.planned({ graph: { ...graph, externalNodes: { ...TYPESCRIPT, ...OXLINT } }, project: 'lib', target: 'check--oxlint' });

        expect({ status: resolved.status, unprinted: printed.filter((specifier) => !resolved.stdout.includes(`"${specifier}"`)) }).toStrictEqual({ status: 0, unprinted: [] });
        expect({ files: read.filter((file) => !hashed.includes(file)), packages: packages.filter((name) => !external.includes(name)) }).toStrictEqual({ files: [], packages: [] });
    });

    it('omits unmatched override jsPlugins from a leaf library externalDependencies', async ({ workspace }) => {
        workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
            .write({ ...LIB, ...PLUGINS, '.oxlintrc.json': '{"jsPlugins":["eslint-plugin-y"],"overrides":[{"files":["**/other/**/*.ts"],"jsPlugins":["eslint-plugin-x"]}]}', 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/index.ts': 'export const value = 1;\n' });
        const graph = await workspace.graph(plugin);
        const { external } = await workspace.planned({ graph: { ...graph, externalNodes: { ...TYPESCRIPT, ...OXLINT } }, project: 'lib', target: 'check--oxlint' });

        expect(external).toContain('npm:eslint-plugin-y');
        expect(external).not.toContain('npm:eslint-plugin-x');
    });
});

describe('running native @nx/oxlint:lint check--oxlint', () => {
    it.for([
        { options: {}, success: true },
        { options: { denyWarnings: true }, success: false },
    ])('fails on a warning the oxlint configuration raises only where its options deny warnings ($options)', async ({ options, success }, { workspace }) => {
        workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
            .write({ ...LIB, 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/index.ts': 'debugger;\nexport const value = 1;', '.oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'warn' }, options }) });
        const graph = await workspace.graph(plugin);

        await expect(workspace.execute(oxlintExecutor(workspace).single, { graph, project: 'lib', target: 'check--oxlint' })).resolves.toMatchObject({ success });
    });

    it('uses the nearest Oxlint warning policy even when an ancestor config has a longer path', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
            .write({
                'package.json': '{"name":"root","workspaces":["a"]}',
                'package-lock.json': '',
                'oxlint.config.mts': 'export default { options: { denyWarnings: false } };',
                'a/package.json': '{"name":"a"}',
                'a/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'a/index.ts': 'debugger;',
                'a/.oxlintrc.json': '{"options":{"denyWarnings":true},"rules":{"no-debugger":"warn"}}',
            })
            .graph(plugin);

        expect(graph.nodes['a']?.data.targets?.['check--oxlint']?.options).toMatchObject({ denyWarnings: true });
        await expect(workspace.execute(oxlintExecutor(workspace).single, { graph, project: 'a', target: 'check--oxlint' })).resolves.toMatchObject({ success: false });
    });

    it('runs Oxlint across multiple projects in one native batch alongside isolated check--tsc tasks and forwards explicit oxlintConfig', async ({ workspace }) => {
        workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
            .write({
                'package.json': '{"name":"root","workspaces":["libs/*"]}',
                'package-lock.json': '',
                '.config/oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'error' }, options: { denyWarnings: true } }),
                'libs/clean/package.json': '{"name":"clean","private":true}',
                'libs/clean/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'libs/clean/index.ts': 'export const ok: number = 1;\n',
                'libs/lint-bad/package.json': '{"name":"lint-bad"}',
                'libs/lint-bad/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'libs/lint-bad/index.ts': 'debugger;\nexport const value = 1;\n',
                'libs/type-bad/package.json': '{"name":"type-bad"}',
                'libs/type-bad/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'libs/type-bad/index.ts': "export const value: number = 'bad';\n",
            });
        const graph = await workspace.graph(plugin, { oxlintConfig: '.config/oxlintrc.json' });

        const lintResults = await workspace.batch(oxlintExecutor(workspace).batch, { graph, projects: ['clean', 'lint-bad', 'type-bad'], target: 'check--oxlint' });

        expect({ clean: lintResults['clean:check--oxlint']?.success, lintBad: lintResults['lint-bad:check--oxlint']?.success, typeBadLint: lintResults['type-bad:check--oxlint']?.success, cleanTargets: Record.keys(graph.nodes['clean']?.data.targets ?? {}).toSorted() }).toStrictEqual({
            clean: true,
            lintBad: false,
            typeBadLint: true,
            cleanTargets: ['check', 'check--oxlint', 'check--tsc', 'fix'],
        });
        await expect(workspace.execute(build, { graph, project: 'type-bad', target: 'check--tsc' })).rejects.toThrow(/tsc exited/v);
    });
});
