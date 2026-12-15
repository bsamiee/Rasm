import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { refused } from '@rasm/testing-nx/refused';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","workspaces":["libs/*","libs/*/*"]}', 'package-lock.json': '' };
const CHECKED = '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}';
const EMITTING = '{"files":["index.ts"],"compilerOptions":{"outDir":"dist"}}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetsMatching = (graph: ProjectGraph, project: string, prefix: RegExp): readonly string[] =>
    Record.keys(graph.nodes[project]?.data.targets ?? {})
        .filter((key) => prefix.test(key))
        .toSorted();

// --- [COMPOSITION] ---------------------------------------------------------------------

const { it } = Workspace;

describe('projects nx check type-checks', () => {
    it.for([
        {
            case: 'beside a package.json the root workspaces cover',
            files: { 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' },
            checked: ['lib:check'],
        },
        {
            case: 'beside a project.json',
            files: { 'apps/app/project.json': '{"name":"app"}', 'apps/app/tsconfig.json': CHECKED, 'apps/app/index.ts': 'export {};' },
            checked: ['app:check'],
        },
        {
            case: 'beside a package.json outside the root workspaces',
            files: { 'tools/tool/package.json': '{"name":"tool"}', 'tools/tool/tsconfig.json': CHECKED, 'tools/tool/index.ts': 'export {};' },
            checked: [],
        },
        {
            case: 'at workspace root whose solution references programs of other projects only',
            files: {
                'tsconfig.json': '{"files":[],"references":[{"path":"./libs/lib"}]}',
                'libs/lib/package.json': '{"name":"lib"}',
                'libs/lib/tsconfig.json': CHECKED,
                'libs/lib/index.ts': 'export {};',
            },
            checked: ['lib:check'],
        },
    ])('schedules $checked for nx check of a tsconfig.json $case', async ({ files, checked }, { workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({ ...ROOT, ...files })
            .graph(plugin);

        const { tasks } = Workspace.taskGraph({
            graph,
            projects: Record.keys(graph.nodes).filter((project) => 'check' in (graph.nodes[project]?.data.targets ?? {})),
            targets: ['check'],
        });

        expect(Record.keys(tasks).filter((task) => task.endsWith(':check'))).toStrictEqual(checked);
    });

    it.for([
        {
            case: 'a program emitting into an outDir apart from its sources clears earlier outputs and build information first',
            target: 'build--tsc',
            files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}' },
            expected: {
                executor: '@rasm/nx-typescript:build',
                options: { commands: [['tsc']], stale: ['dist/**/*.{js,cjs,mjs,jsx}', 'dist/**/*.{d.ts,d.cts,d.mts}', 'dist/tsconfig.tsbuildinfo'], cwd: 'libs/lib' },
                description: 'Removes earlier outputs and build information, then emits JavaScript and declarations, type-checking every program it builds',
            },
        },
        {
            case: 'a program emitting beside its sources clears nothing',
            target: 'build--tsc',
            files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"declaration":true}}' },
            expected: {
                executor: '@rasm/nx-typescript:build',
                options: { commands: [['tsc']], cwd: 'libs/lib' },
                description: 'Emits JavaScript and declarations, type-checking every program it builds',
            },
        },
        {
            case: 'a solution compiles each program it lists in reference order',
            target: 'build--tsc',
            files: {
                'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.lib.json"},{"path":"./tsconfig.core.json"}]}',
                'libs/lib/tsconfig.lib.json': '{"files":["index.ts"],"references":[{"path":"./tsconfig.core.json"}],"compilerOptions":{"composite":true}}',
                'libs/lib/tsconfig.core.json': '{"files":["core.ts"],"compilerOptions":{"composite":true}}',
                'libs/lib/core.ts': 'export {};',
            },
            expected: {
                executor: '@rasm/nx-typescript:build',
                options: {
                    commands: [
                        ['tsc', '-p', 'tsconfig.core.json'],
                        ['tsc', '-p', 'tsconfig.lib.json'],
                    ],
                    cwd: 'libs/lib',
                },
                description: 'Emits JavaScript and declarations, type-checking every program it builds',
            },
        },
        {
            case: 'a noEmit program checks types and clears nothing',
            target: 'check--tsc',
            files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true,"incremental":true}}' },
            expected: { executor: '@rasm/nx-typescript:build', options: { commands: [['tsc']], cwd: 'libs/lib' }, description: 'Checks TypeScript types' },
        },
    ])('infers $target where $case', async ({ target, files, expected: { executor, options, description } }, { workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({ ...ROOT, 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/index.ts': 'export {};', ...files })
            .graph(plugin);
        const inferred = graph.nodes['lib']?.data.targets?.[target];

        expect({ executor: inferred?.executor, options: inferred?.options, description: inferred?.metadata?.description }).toStrictEqual({ executor, options, description });
    });

    it('builds an emitting project with vite.config.* through build--tsc under an nx:noop build aggregator, and schedules downstream checks after that build', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript)
            .write({
                ...ROOT,
                'libs/hybrid/package.json': '{"name":"hybrid"}',
                'libs/hybrid/tsconfig.json': EMITTING,
                'libs/hybrid/vite.config.ts': 'export default {};\n',
                'libs/hybrid/index.ts': 'export const value = 1;',
                'libs/consumer/package.json': '{"name":"consumer","nx":{"implicitDependencies":["hybrid"]}}',
                'libs/consumer/tsconfig.json': CHECKED,
                'libs/consumer/index.ts': 'export {};',
            })
            .graph(plugin);

        expect(targetsMatching(graph, 'hybrid', /^build/u)).toStrictEqual(['build', 'build--tsc']);
        expect(graph.nodes['hybrid']?.data.targets?.['build']).toMatchObject({ executor: 'nx:noop', dependsOn: [{ target: 'build--*' }] });
        expect(graph.nodes['hybrid']?.data.targets?.['build--tsc']).toMatchObject({
            executor: '@rasm/nx-typescript:build',
            options: { commands: [['tsc']], cwd: 'libs/hybrid' },
        });
        expect(Workspace.taskGraph({ graph, projects: ['consumer'], targets: ['check'] }).dependencies).toStrictEqual({
            'consumer:check': [{ id: 'consumer:check--tsc' }],
            'consumer:check--tsc': [{ id: 'hybrid:build' }],
            'hybrid:build': [{ id: 'hybrid:build--tsc' }],
            'hybrid:build--tsc': [],
        });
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
            .write({
                ...ROOT,
                'libs/lib/package.json': '{"name":"lib","version":"1.0.0"}',
                'libs/lib/tsconfig.json': EMITTING,
                'libs/lib/index.ts': 'export {};',
            })
            .graph(plugin, { buildTargetName: 'compile', packTargetName: 'tarball' });

        const targets = Record.keys(graph.nodes['lib']?.data.targets ?? {});

        expect(targets).toContain('compile');
        expect(targets).toContain('tarball');
        expect(graph.nodes['lib']?.data.targets?.['tarball']?.dependsOn).toContain('compile');
        expect(graph.nodes['lib']?.data.targets?.['attach']?.dependsOn).toStrictEqual(['tarball']);
    });

    it('emits isolated check--* and fix--* targets with nx:noop aggregators for oxlint, stylelint, publint, and tsc', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), import.meta.resolve('stylelint/package.json'), new URL('../package.json', import.meta.resolve('publint')).href)
            .write({
                ...ROOT,
                '.oxlintrc.json': '{}',
                'libs/stylelint-plugin/package.json': '{"name":"@test/stylelint-plugin","type":"module","exports":{".":"./plugin.ts"}}',
                'libs/stylelint-plugin/plugin.ts': 'export const Stylelint = { plugins: [] };\n',
                'libs/ui/package.json': '{"name":"@test/ui","version":"1.0.0","type":"module","exports":{"./theme":"./theme.ts"}}',
                'libs/ui/tsconfig.json': EMITTING,
                'libs/ui/index.ts': 'export {};',
                'libs/ui/theme.ts': 'export const Theme = {};\n',
                'libs/ui/styles.css': '@layer components { .box { display: block; } }\n',
                'libs/app/package.json': '{"name":"@test/app","type":"module","dependencies":{"@test/ui":"workspace:*"}}',
                'libs/app/tsconfig.json': CHECKED,
                'libs/app/index.ts': 'export {};',
                'libs/app/theme.config.ts': "import '@test/ui/theme';\nexport default {};\n",
                'libs/app/page.css': '@layer app { .page { display: block; } }\n',
                'libs/app/child/package.json': '{"name":"@test/child","type":"module"}',
                'libs/app/child/widget.css': '@layer components { .widget { display: block; } }\n',
                'libs/styles-only/package.json': '{"name":"@test/styles-only","version":"1.0.0","type":"module"}',
                'libs/styles-only/tokens.css': '@layer tokens { :root { --a: 1; } }\n',
                'libs/plain/package.json': '{"name":"@test/plain","type":"module"}',
                'libs/plain/tsconfig.json': CHECKED,
                'libs/plain/index.ts': 'export {};',
                '.config/stylelint.config.ts': `import { Stylelint } from '@test/stylelint-plugin';
export const loadTheme = () => import('@test/ui/theme');
export default { plugins: [...Stylelint.plugins], rules: {} };
`,
            })
            .install(pathToFileURL(join(workspace.root, 'libs/stylelint-plugin/package.json')).href, pathToFileURL(join(workspace.root, 'libs/ui/package.json')).href)
            .graph(plugin, { stylelintConfig: '.config/stylelint.config.ts' });

        expect({
            ui: targetsMatching(graph, '@test/ui', /^(?:check|fix)/u),
            stylesOnly: targetsMatching(graph, '@test/styles-only', /^(?:check|fix)/u),
            plain: targetsMatching(graph, '@test/plain', /^(?:check|fix)/u),
        }).toStrictEqual({
            ui: ['check', 'check--oxlint', 'check--publint', 'check--stylelint', 'fix', 'fix--oxlint', 'fix--stylelint'],
            stylesOnly: ['check', 'check--publint', 'check--stylelint', 'fix'],
            plain: ['check', 'check--oxlint', 'check--tsc', 'fix'],
        });

        expect(graph.nodes['@test/ui']?.data.targets?.['check']).toMatchObject({
            executor: 'nx:noop',
            dependsOn: [{ target: 'check--*', params: 'forward' }],
        });
        expect(graph.nodes['@test/ui']?.data.targets?.['check--oxlint']).toMatchObject({
            executor: '@nx/oxlint:lint',
            cache: true,
            metadata: { technologies: ['oxlint'] },
        });
        expect(graph.nodes['@test/ui']?.data.targets?.['check--publint']).toMatchObject({
            executor: 'nx:run-commands',
            cache: true,
            dependsOn: ['pack'],
            options: { command: 'publint run libs/ui/test-ui-1.0.0.tgz --strict' },
            inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }, { externalDependencies: ['publint'] }],
            metadata: { technologies: ['publint'] },
        });
        expect(graph.nodes['@test/ui']?.data.targets?.['check--stylelint']).toMatchObject({
            executor: 'nx:run-commands',
            cache: true,
            options: {
                cwd: 'libs/ui',
                env: { NODE_OPTIONS: '--throw-deprecation' },
                command: "stylelint --config ../../.config/stylelint.config.ts '**/*.css'",
            },
            inputs: ['{projectRoot}/**/*.css', '^{projectRoot}/**/*.css', '{workspaceRoot}/.config/stylelint.config.ts', '{workspaceRoot}/libs/stylelint-plugin/**/*.{ts,mts,cts,js,mjs,cjs,json}', '{workspaceRoot}/libs/ui/**/*.{ts,mts,cts,js,mjs,cjs,json}', { externalDependencies: ['stylelint'] }],
            metadata: { technologies: ['stylelint'] },
        });
        expect(graph.nodes['@test/ui']?.data.targets?.['fix']).toMatchObject({
            executor: 'nx:noop',
            dependsOn: [{ target: 'fix--*', params: 'forward' }],
        });
        expect(graph.nodes['@test/ui']?.data.targets?.['fix--oxlint']).toMatchObject({ executor: '@nx/oxlint:lint', options: { fix: true } });
        expect(graph.nodes['@test/ui']?.data.targets?.['fix--stylelint']).toMatchObject({
            executor: 'nx:run-commands',
            options: {
                cwd: 'libs/ui',
                env: { NODE_OPTIONS: '--throw-deprecation' },
                command: "stylelint --config ../../.config/stylelint.config.ts --fix '**/*.css'",
            },
        });
        expect(graph.nodes['@test/styles-only']?.data.targets?.['fix']).toMatchObject({
            executor: 'nx:run-commands',
            options: { cwd: 'libs/styles-only', command: "stylelint --config ../../.config/stylelint.config.ts --fix '**/*.css'" },
        });
        expect(graph.nodes['@test/app']?.data.targets?.['check--stylelint']).toMatchObject({
            options: {
                command: "stylelint --config ../../.config/stylelint.config.ts --ignore-pattern 'child/**' '**/*.css'",
            },
            inputs: [
                '{projectRoot}/**/*.css',
                '!{projectRoot}/child/**',
                '^{projectRoot}/**/*.css',
                '{projectRoot}/theme.config.ts',
                '{workspaceRoot}/.config/stylelint.config.ts',
                '{workspaceRoot}/libs/stylelint-plugin/**/*.{ts,mts,cts,js,mjs,cjs,json}',
                '{workspaceRoot}/libs/ui/**/*.{ts,mts,cts,js,mjs,cjs,json}',
                { externalDependencies: ['stylelint'] },
            ],
        });
    });

    it('emits check--publint and check--stylelint under nx:noop check without check--tsc when an emitting publishable package lacks oxlint', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, import.meta.resolve('stylelint/package.json'), new URL('../package.json', import.meta.resolve('publint')).href)
            .write({
                ...ROOT,
                'libs/pub/package.json': '{"name":"@test/pub","version":"1.0.0","type":"module"}',
                'libs/pub/tsconfig.json': EMITTING,
                'libs/pub/index.ts': 'export {};',
                'libs/pub/view.css': '@layer components { .view { display: block; } }\n',
                '.config/stylelint.config.ts': 'export default { rules: {} };\n',
            })
            .graph(plugin, { stylelintConfig: '.config/stylelint.config.ts' });

        expect(targetsMatching(graph, '@test/pub', /^check/u)).toStrictEqual(['check', 'check--publint', 'check--stylelint']);
        expect(graph.nodes['@test/pub']?.data.targets?.['check']).toMatchObject({
            executor: 'nx:noop',
            dependsOn: [{ target: 'check--*', params: 'forward' }],
        });
    });

    it('refuses graph when compiler package does not resolve, naming it', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({
            ...ROOT,
            'libs/lib/package.json': '{"name":"lib"}',
            'libs/lib/tsconfig.json': '{"files":["index.ts"]}',
            'libs/lib/index.ts': 'export {};',
        });

        await expect(workspace.graph(plugin, { compiler: '@absent/compiler' })).rejects.toSatisfy(refused(/@absent\/compiler does not resolve/u));
    });
});
