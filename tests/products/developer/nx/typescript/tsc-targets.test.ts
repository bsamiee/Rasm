import plugin from '@rasm/nx-typescript';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '' };
const CHECKED = '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}';
const EMITTING = '{"files":["index.ts"],"compilerOptions":{"outDir":"dist"}}';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('projects nx check type-checks', () => {
    it.for([
        { case: 'beside a package.json the root workspaces cover', files: { 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' }, checked: ['lib:check'] },
        { case: 'beside a project.json', files: { 'apps/app/project.json': '{"name":"app"}', 'apps/app/tsconfig.json': CHECKED, 'apps/app/index.ts': 'export {};' }, checked: ['app:check'] },
        { case: 'beside a package.json outside the root workspaces', files: { 'tools/tool/package.json': '{"name":"tool"}', 'tools/tool/tsconfig.json': CHECKED, 'tools/tool/index.ts': 'export {};' }, checked: [] },
        {
            case: 'at workspace root whose solution references programs of other projects only',
            files: { 'tsconfig.json': '{"files":[],"references":[{"path":"./libs/lib"}]}', 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' },
            checked: ['lib:check'],
        },
    ])('schedules $checked for nx check of a tsconfig.json $case', async ({ files, checked }, { workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({ ...ROOT, ...files })
            .graph(plugin);

        const { tasks } = Workspace.taskGraph({ graph, projects: Record.keys(graph.nodes).filter((project) => 'check' in (graph.nodes[project]?.data.targets ?? {})), targets: ['check'] });

        expect(Record.keys(tasks).filter((task) => task.endsWith(':check'))).toStrictEqual(checked);
    });

    it('schedules for an emitting project its build after upstream build, with no no-op check--tsc, and schedules build before check on publishable packages', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, new URL('../package.json', import.meta.resolve('publint')).href)
            .write({
                ...ROOT,
                'libs/lib/package.json': '{"name":"lib"}',
                'libs/lib/tsconfig.json': EMITTING,
                'libs/lib/index.ts': 'export {};',
                'libs/pub/package.json': '{"name":"pub","version":"1.0.0","nx":{"implicitDependencies":["lib"]}}',
                'libs/pub/tsconfig.json': EMITTING,
                'libs/pub/index.ts': 'export {};',
            })
            .graph(plugin);

        expect(graph.nodes['lib']?.data.targets?.['check--tsc']).toBeUndefined();
        expect(graph.nodes['lib']?.data.targets?.['check']).toBeUndefined();
        expect(Workspace.taskGraph({ graph, projects: ['pub'], targets: ['check'] }).dependencies).toMatchObject({
            'pub:check': [{ id: 'lib:build' }, { id: 'pub:build' }],
            'pub:build': [{ id: 'lib:build' }],
        });
    });

    it('splits check into check--typescript and check--publint when both oxlint and publint resolve', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), new URL('../package.json', import.meta.resolve('publint')).href)
            .write({
                ...ROOT,
                '.oxlintrc.json': '{}',
                'libs/pub/package.json': '{"name":"pub","version":"1.0.0"}',
                'libs/pub/tsconfig.json': EMITTING,
                'libs/pub/index.ts': 'export {};',
            })
            .graph(plugin);

        expect(
            Record.keys(graph.nodes['pub']?.data.targets ?? {})
                .filter((key) => key.startsWith('check'))
                .toSorted(),
        ).toStrictEqual(['check', 'check--publint', 'check--typescript']);
        expect(Workspace.taskGraph({ graph, projects: ['pub'], targets: ['check'] }).dependencies).toMatchObject({
            'pub:check': [{ id: 'pub:check--typescript' }, { id: 'pub:check--publint' }],
            'pub:check--publint': [{ id: 'pub:build' }],
        });
    });

    it('emits build--typescript on an emitting project with vite.config.* and wires downstream tasks to build--typescript rather than build--vite', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({
                ...ROOT,
                'libs/hybrid/package.json': '{"name":"hybrid"}',
                'libs/hybrid/tsconfig.json': EMITTING,
                'libs/hybrid/vite.config.ts': 'export default {};\n',
                'libs/hybrid/index.ts': 'export const value = 1;',
                'libs/consumer/package.json': '{"name":"consumer","dependencies":{"hybrid":"workspace:*"}}',
                'libs/consumer/tsconfig.json': CHECKED,
                'libs/consumer/index.ts': 'export {};',
            })
            .graph(plugin);

        expect(Record.keys(graph.nodes['hybrid']?.data.targets ?? {})).toContain('build--typescript');
        expect(graph.nodes['consumer']?.data.targets?.['check']?.dependsOn).toContainEqual({ projects: ['hybrid'], target: 'build--typescript' });
    });

    it('writes OS constraints to metadata.platforms and emits zero technology:* or os:* tags', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({
                ...ROOT,
                'libs/mac/package.json': '{"name":"mac","version":"1.0.0","os":["darwin"]}',
                'libs/mac/tsconfig.json': CHECKED,
                'libs/mac/index.ts': 'export {};',
            })
            .graph(plugin);

        const node = graph.nodes['mac']?.data;

        expect(node?.metadata?.['platforms']).toStrictEqual(['darwin']);
        expect(node?.tags?.filter((tag) => !tag.startsWith('npm:'))).toStrictEqual(['release']);
    });

    it('honors target name overrides from plugin options', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({ ...ROOT, 'libs/lib/package.json': '{"name":"lib","version":"1.0.0"}', 'libs/lib/tsconfig.json': EMITTING, 'libs/lib/index.ts': 'export {};' })
            .graph(plugin, { buildTargetName: 'compile', packTargetName: 'tarball' });

        const targets = Record.keys(graph.nodes['lib']?.data.targets ?? {});

        expect(targets).toContain('compile');
        expect(targets).toContain('tarball');
        expect(graph.nodes['lib']?.data.targets?.['tarball']?.dependsOn).toContain('compile{,--*}');
        expect(graph.nodes['lib']?.data.targets?.['attach']?.dependsOn).toStrictEqual(['tarball']);
    });

    it('refuses graph when compiler package does not resolve, naming it', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({ ...ROOT, 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': '{"files":["index.ts"]}', 'libs/lib/index.ts': 'export {};' });

        await expect(workspace.graph(plugin, { compiler: '@absent/compiler' })).rejects.toSatisfy(refused(/@absent\/compiler\/async opens no snapshot/u));
    });
});
