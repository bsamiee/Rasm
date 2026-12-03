import { rmSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { PluginCache } from '@nx/devkit/internal';
import { createNodes } from '@rasm/nx-typescript';
import { it, typescript } from '@rasm/testing/nx';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect } from 'vitest';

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
const SOLUTION = {
    'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.solution.json"}]}',
    'libs/lib/tsconfig.solution.json': '{"files":[],"references":[{"path":"./tsconfig.first.json"}]}',
    'libs/lib/tsconfig.first.json': '{"files":["src/index.ts"],"compilerOptions":{"outDir":"first"}}',
    'libs/lib/tsconfig.second.json': '{"files":["src/index.ts"],"compilerOptions":{"outDir":"second"}}',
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
        { case: 'the extended base config turns emitting on', before: {}, files: { 'tsconfig.base.json': '{"compilerOptions":{"strict":true,"outDir":"dist"}}' } },
    ])('infers from a warm cache what a cold read infers after $case', async ({ before, files }, { workspace }) => {
        workspace.install(typescript).write({ ...WORKSPACE, ...before });
        const initial = targets(await workspace.graph({ createNodes }));

        const warm = targets(await workspace.write(files).graph({ createNodes }));
        rmSync(workspaceDataDirectoryForWorkspace(workspace.root), { recursive: true, force: true });
        const cold = targets(await workspace.graph({ createNodes }));

        expect(cold).not.toStrictEqual(initial);
        expect(warm).toStrictEqual(cold);
    });

    it('infers what a cold read infers from a cache whose entries an earlier plugin release wrote without the fields this one reads', async ({ workspace }) => {
        workspace.install(typescript).write(WORKSPACE);
        const cold = targets(await workspace.graph({ createNodes }));
        const file = join(workspaceDataDirectoryForWorkspace(workspace.root), 'typescript.hash');
        const previous = new PluginCache(file, {});
        previous.set('libs/lib/tsconfig.json', { sources: ['libs/lib/tsconfig.json'], digest: 'previous-release', stamp: 'previous-release' });
        previous.writeToDisk();

        const warm = targets(await workspace.graph({ createNodes }));

        expect(new PluginCache(file).has('libs/lib/tsconfig.json')).toBe(true);
        expect(warm).toStrictEqual(cold);
    });

    it('infers the targets it read before once the compiler stops resolving, while every config and source is unchanged', async ({ workspace }) => {
        workspace.install(typescript).write(WORKSPACE);
        const fresh = targets(await workspace.graph({ createNodes }));

        const cached = targets(await workspace.remove('node_modules/typescript').graph({ createNodes }));

        expect([fresh['app']?.['check--tsc'], fresh['lib']?.['check--tsc']]).not.toContain(undefined);
        expect(cached).toStrictEqual(fresh);
    });

    it('changes the warm build when a referenced solution switches programs and leaves out a sibling it no longer reads', async ({ workspace }) => {
        workspace.install(typescript).write({ ...WORKSPACE, ...SOLUTION });
        const build = async () => {
            const { nodes } = await workspace.graph({ createNodes });
            return nodes['lib']?.data.targets?.['build--tsc'];
        };
        const initial = await build();

        workspace.write({ 'libs/lib/tsconfig.solution.json': '{"files":[],"references":[{"path":"./tsconfig.second.json"}]}' });
        const warm = await build();
        workspace.write({ 'libs/lib/tsconfig.first.json': '{"files":["src/index.ts"],"compilerOptions":{"outDir":"unused"}}' });
        const unrelated = await build();
        rmSync(workspaceDataDirectoryForWorkspace(workspace.root), { recursive: true, force: true });
        const cold = await build();

        expect(initial?.options).toMatchObject({ commands: ['tsc -p tsconfig.first.json'] });
        expect(cold?.options).toMatchObject({ commands: ['tsc -p tsconfig.second.json'] });
        expect(warm).toStrictEqual(cold);
        expect(unrelated).toStrictEqual(cold);
        expect(cold?.inputs?.filter((input) => typeof input === 'string' && input.includes('/tsconfig.'))).toStrictEqual(['{workspaceRoot}/libs/lib/tsconfig.json', '{workspaceRoot}/libs/lib/tsconfig.solution.json', '{workspaceRoot}/libs/lib/tsconfig.second.json']);
    });
});
