import fs, { rmSync } from 'node:fs';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = {
    'package.json': '{"name":"root","workspaces":["libs/*","apps/*"]}',
    'package-lock.json': '',
    'tsconfig.base.json': '{"compilerOptions":{"strict":true,"noEmit":true}}',
    'apps/app/package.json': '{"name":"app"}',
    'apps/app/tsconfig.json': '{"extends":"../../tsconfig.base.json","files":["main.ts"],"references":[{"path":"../../libs/shared"}],"compilerOptions":{"module":"preserve"}}',
    'apps/app/main.ts': "export * from './helper';\n",
    'apps/app/helper.ts': 'export const helper = 1;\n',
    'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.one.json"}]}',
    'libs/shared/tsconfig.one.json': '{"files":["index.ts"]}',
    'libs/shared/tsconfig.two.json': '{"files":["index.ts"]}',
    'libs/shared/index.ts': 'export {};\n',
    'libs/lib/package.json': '{"name":"lib"}',
    'libs/lib/tsconfig.json': '{"include":["src"],"compilerOptions":{"noEmit":true}}',
    'libs/lib/src/index.ts': 'export {};\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const targets = (graph: ProjectGraph) => Object.fromEntries(Object.values(graph.nodes).map(({ name, data }) => [name, data.targets]));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tsc inference reused across graph runs', () => {
    it.for([
        { case: 'a missing tsconfig another folder references appears', before: { 'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.one.json"},{"path":"./tsconfig.four.json"}]}' }, files: { 'libs/shared/tsconfig.four.json': '{"files":["index.ts"]}' } },
        { case: 'a file appears in a new folder the include covers', before: {}, files: { 'libs/lib/src/nested/added.ts': 'export {};\n' } },
        { case: 'a listed file starts importing a file no files entry names', before: {}, files: { 'apps/app/helper.ts': "export * from './extra';\n", 'apps/app/extra.ts': 'export const extra = 2;\n' } },
        { case: 'the tsconfig another folder holds references another program', before: {}, files: { 'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.two.json"}]}' } },
        {
            case: 'a nested project takes ownership of a referenced program',
            before: { 'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./src/tsconfig.lib.json"}]}', 'libs/lib/src/tsconfig.lib.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}' },
            files: { 'libs/lib/src/project.json': '{"name":"nested"}' },
        },
        {
            case: 'a gitignored source starts importing a file outside the project',
            before: { '.gitignore': 'libs/lib/src/generated.ts\n', 'libs/lib/src/generated.ts': 'export {};\n', 'libs/other/x.ts': 'export const x = 1;\n' },
            files: { 'libs/lib/src/generated.ts': "export * from '../../other/x';\n" },
        },
        {
            case: 'a solution the tsconfig references switches programs',
            before: {
                'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.solution.json"}]}',
                'libs/lib/tsconfig.solution.json': '{"files":[],"references":[{"path":"./tsconfig.first.json"}]}',
                'libs/lib/tsconfig.first.json': '{"files":["src/index.ts"],"compilerOptions":{"outDir":"first"}}',
                'libs/lib/tsconfig.second.json': '{"files":["src/index.ts"],"compilerOptions":{"outDir":"second"}}',
            },
            files: { 'libs/lib/tsconfig.solution.json': '{"files":[],"references":[{"path":"./tsconfig.second.json"}]}' },
        },
        { case: 'the extended base config turns emitting on', before: {}, files: { 'tsconfig.base.json': '{"compilerOptions":{"strict":true,"outDir":"dist"}}' } },
    ])('infers from a warm cache what a cold read infers after $case', async ({ before, files }, { workspace }) => {
        workspace.install(Workspace.typescript).write({ ...WORKSPACE, ...before });
        const initial = targets(await workspace.graph(plugin));

        const warm = targets(await workspace.write(files).graph(plugin));
        rmSync(workspaceDataDirectoryForWorkspace(workspace.root), { recursive: true, force: true });
        const cold = targets(await workspace.graph(plugin));

        expect(cold).not.toStrictEqual(initial);
        expect(warm).toStrictEqual(cold);
    });

    it('infers the targets it read before once the compiler stops resolving, while every config and source is unchanged', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write(WORKSPACE);
        const fresh = targets(await workspace.graph(plugin));

        const cached = targets(await workspace.remove('node_modules/typescript').graph(plugin));

        expect([fresh['app']?.['check'], fresh['lib']?.['check']]).not.toContain(undefined);
        expect(cached).toStrictEqual(fresh);
    });

    it('caches unregistered tsconfigs and dual-manifest project.json files so warm passes never re-read manifests', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({
            ...WORKSPACE,
            'apps/app/project.json': '{"name":"app"}',
        });
        const files = ['package.json', 'apps/app/package.json', 'apps/app/project.json', 'apps/app/tsconfig.json', 'libs/shared/tsconfig.json', 'libs/lib/package.json', 'libs/lib/tsconfig.json'] as const;
        const context = { workspaceRoot: workspace.root, nxJsonConfiguration: {} };
        const createNodes = plugin.createNodes?.[1];
        const first = await createNodes?.(files, {}, context);

        const readSpy = vi.spyOn(fs, 'readFileSync');
        const second = await createNodes?.(files, {}, context);

        expect([second, readSpy.mock.calls.filter(([file]) => String(file).endsWith('package.json') || String(file).endsWith('tsconfig.json')).length]).toStrictEqual([first, 0]);
    });
});
