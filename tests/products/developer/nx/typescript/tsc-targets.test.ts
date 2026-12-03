import { createNodes } from '@rasm/nx-typescript';
import { refused } from '@rasm/testing/errors';
import { it, taskGraph, typescript } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '' };
const CHECKED = '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('projects nx check type-checks', () => {
    it.for([
        { case: 'beside a package.json the root workspaces cover', files: { 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' }, checked: ['lib:check--tsc'] },
        { case: 'beside a project.json', files: { 'apps/app/project.json': '{"name":"app"}', 'apps/app/tsconfig.json': CHECKED, 'apps/app/index.ts': 'export {};' }, checked: ['app:check--tsc'] },
        { case: 'beside a package.json outside the root workspaces', files: { 'tools/tool/package.json': '{"name":"tool"}', 'tools/tool/tsconfig.json': CHECKED, 'tools/tool/index.ts': 'export {};' }, checked: [] },
        {
            case: 'at a workspace root whose solution references programs of other projects alone',
            files: { 'tsconfig.json': '{"files":[],"references":[{"path":"./libs/lib"}]}', 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' },
            checked: ['lib:check--tsc'],
        },
    ])('schedules $checked for nx check of a tsconfig.json $case', async ({ files, checked }, { workspace }) => {
        const graph = await workspace
            .install(typescript)
            .write({ ...ROOT, ...files })
            .graph({ createNodes });

        const { tasks } = taskGraph(
            graph,
            Object.keys(graph.nodes).filter((project) => 'check' in (graph.nodes[project]?.data.targets ?? {})),
            ['check'],
        );

        expect(Object.keys(tasks).filter((task) => task.endsWith(':check--tsc'))).toStrictEqual(checked);
    });

    it('schedules for nx check of an emitting project its build after the build of the project it depends on', async ({ workspace }) => {
        const emitting = '{"files":["index.ts"],"compilerOptions":{"outDir":"dist"}}';
        const graph = await workspace
            .install(typescript)
            .write({ ...ROOT, 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': emitting, 'libs/lib/index.ts': 'export {};', 'apps/app/project.json': '{"name":"app","implicitDependencies":["lib"]}', 'apps/app/tsconfig.json': emitting, 'apps/app/index.ts': 'export {};' })
            .graph({ createNodes });

        const { dependencies } = taskGraph(graph, ['app'], ['check']);

        expect(dependencies).toMatchObject({ 'app:check': [{ id: 'app:check--tsc' }], 'app:check--tsc': [{ id: 'app:build--tsc' }], 'app:build--tsc': [{ id: 'lib:build--tsc' }] });
    });

    it('refuses the graph when the compiler package does not resolve, naming it', async ({ workspace }) => {
        workspace.install(typescript).write({ ...ROOT, 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': '{"files":["index.ts"]}', 'libs/lib/index.ts': 'export {};' });

        await expect(workspace.graph({ createNodes }, { compiler: '@absent/compiler' })).rejects.toSatisfy(refused(/@absent\/compiler\/sync opens no snapshot/u));
    });
});
