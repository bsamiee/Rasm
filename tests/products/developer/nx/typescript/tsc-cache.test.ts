import { rmSync } from 'node:fs';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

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

const targets = (graph: ProjectGraph) => Record.map(graph.nodes, ({ data }) => data.targets);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('tsc inference reused across graph runs', () => {
    it.for([
        {
            case: 'missing tsconfig another folder references appears',
            before: { 'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.one.json"},{"path":"./tsconfig.four.json"}]}' },
            files: { 'libs/shared/tsconfig.four.json': '{"files":["index.ts"]}' },
        },
        {
            case: 'listed file starts importing file no files entry names',
            before: {},
            files: { 'apps/app/helper.ts': "export * from './extra';\n", 'apps/app/extra.ts': 'export const extra = 2;\n' },
        },
        {
            case: 'tsconfig another folder holds references another program',
            before: {},
            files: { 'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.two.json"}]}' },
        },
        {
            case: 'nested project takes ownership of referenced program',
            before: {
                'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./src/tsconfig.lib.json"}]}',
                'libs/lib/src/tsconfig.lib.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
            },
            files: { 'libs/lib/src/project.json': '{"name":"nested"}' },
        },
        {
            case: 'extended base config turns emitting on',
            before: {},
            files: { 'tsconfig.base.json': '{"compilerOptions":{"strict":true,"outDir":"dist"}}' },
        },
    ])('infers from warm cache what cold read infers after $case', async ({ before, files }, { workspace }) => {
        workspace.install(Workspace.typescript).write({ ...WORKSPACE, ...before });
        const initial = targets(await workspace.graph(plugin));

        const warm = targets(await workspace.write(files).graph(plugin));
        rmSync(NxWorkspace.dataDirectory(workspace.root), { recursive: true, force: true });
        const cold = targets(await workspace.graph(plugin));

        expect(cold).not.toStrictEqual(initial);
        expect(warm).toStrictEqual(cold);
    });

    it('keeps warm cache intact across source body edits and even when the compiler stops resolving', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write(WORKSPACE);
        const fresh = targets(await workspace.graph(plugin));

        const cached = targets(await workspace.write({ 'libs/lib/src/index.ts': 'export const edited = 1;\n' }).remove('node_modules/typescript').graph(plugin));

        expect([fresh['app']?.['check--tsc'], fresh['lib']?.['check--tsc']]).not.toContain(undefined);
        expect(cached).toStrictEqual(fresh);
    });
});
