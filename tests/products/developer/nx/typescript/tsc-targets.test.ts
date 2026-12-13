import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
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

    it('schedules for an emitting project its build after upstream build, infers no check without a tool to run, and schedules build before check on publishable packages', async ({ workspace }) => {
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

        expect(targetsMatching(graph, 'lib', /^check/u)).toStrictEqual([]);
        expect(graph.nodes['pub']?.data.targets?.['check']).toMatchObject({ executor: '@rasm/nx-typescript:check', options: { publint: true }, metadata: { technologies: ['publint'] } });
        expect(Workspace.taskGraph({ graph, projects: ['pub'], targets: ['check'] }).dependencies).toStrictEqual({
            'pub:check': [{ id: 'pub:build' }],
            'pub:build': [{ id: 'lib:build' }],
            'lib:build': [],
        });
    });

    it('runs oxlint and publint under one check when both resolve', async ({ workspace }) => {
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

        expect(targetsMatching(graph, 'pub', /^check/u)).toStrictEqual(['check']);
        expect(graph.nodes['pub']?.data.targets?.['check']).toMatchObject({ executor: '@rasm/nx-typescript:check', options: { oxlint: {}, publint: true }, metadata: { technologies: ['oxlint', 'publint'] } });
        expect(Workspace.taskGraph({ graph, projects: ['pub'], targets: ['check'] }).dependencies).toStrictEqual({ 'pub:check': [{ id: 'pub:build' }], 'pub:build': [] });
    });

    it('builds an emitting project with vite.config.* through a tsc build step of its one build, and schedules downstream checks after that build', async ({ workspace }) => {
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

        expect(targetsMatching(graph, 'hybrid', /^build/u)).toStrictEqual(['build']);
        expect(graph.nodes['hybrid']?.data.targets?.['build']).toMatchObject({ executor: '@rasm/nx:run', options: { commands: [{ executor: '@rasm/nx-typescript:build', options: { commands: [['tsc']], cwd: 'libs/hybrid' } }] } });
        expect(Workspace.taskGraph({ graph, projects: ['consumer'], targets: ['check'] }).dependencies).toStrictEqual({ 'consumer:check': [{ id: 'hybrid:build' }], 'hybrid:build': [] });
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
        expect(graph.nodes['lib']?.data.targets?.['tarball']?.dependsOn).toContain('compile');
        expect(graph.nodes['lib']?.data.targets?.['attach']?.dependsOn).toStrictEqual(['tarball']);
    });

    it('runs stylelint under the one check and fix of projects with CSS when stylelintConfig is set and hashes config, plugin, theme, and nested exclusions', async ({ workspace }) => {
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
        }).toStrictEqual({ ui: ['check', 'fix'], stylesOnly: ['check', 'fix'], plain: ['check', 'fix'] });

        expect(graph.nodes['@test/ui']?.data.targets?.['check']).toMatchObject({
            executor: '@rasm/nx-typescript:check',
            cache: true,
            options: {
                publint: true,
                stylelint: { cwd: 'libs/ui', env: { NODE_OPTIONS: '--throw-deprecation' }, command: ['stylelint', '--config', '../../.config/stylelint.config.ts', '--max-warnings', '0', '**/*.css'] },
            },
            inputs: [
                '{workspaceRoot}/libs/ui/package.json',
                '{workspaceRoot}/libs/ui/tsconfig.json',
                '{workspaceRoot}/libs/ui/index.ts',
                '^{projectRoot}/package.json',
                { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
                '{workspaceRoot}/.oxlintrc.json',
                '{projectRoot}/**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}',
                'default',
                { dependentTasksOutputFiles: '**/*' },
                '{projectRoot}/**/*.css',
                '^{projectRoot}/**/*.css',
                '{workspaceRoot}/.config/stylelint.config.ts',
                '{workspaceRoot}/libs/stylelint-plugin/**/*.{ts,mts,cts,js,mjs,cjs,json}',
                '{workspaceRoot}/libs/ui/**/*.{ts,mts,cts,js,mjs,cjs,json}',
                { externalDependencies: ['oxlint', 'publint', 'stylelint'] },
            ],
            metadata: { technologies: ['oxlint', 'publint', 'stylelint'] },
        });
        expect(graph.nodes['@test/ui']?.data.targets?.['fix']).toMatchObject({
            executor: '@rasm/nx:run',
            options: {
                commands: [
                    { executor: '@nx/oxlint:lint', options: { fix: true } },
                    { cwd: 'libs/ui', env: { NODE_OPTIONS: '--throw-deprecation' }, command: ['npx', 'stylelint', '--config', '../../.config/stylelint.config.ts', '--max-warnings', '0', '--fix', '**/*.css'] },
                ],
            },
        });
        expect(graph.nodes['@test/styles-only']?.data.targets?.['fix']).toMatchObject({
            executor: '@rasm/nx:run',
            options: { commands: [{ cwd: 'libs/styles-only', command: ['npx', 'stylelint', '--config', '../../.config/stylelint.config.ts', '--max-warnings', '0', '--fix', '**/*.css'] }] },
        });
        expect(graph.nodes['@test/app']?.data.targets?.['check']).toMatchObject({
            options: {
                stylelint: { command: ['stylelint', '--config', '../../.config/stylelint.config.ts', '--max-warnings', '0', '--ignore-pattern', 'child/**', '**/*.css'] },
            },
            inputs: [
                '{workspaceRoot}/libs/app/package.json',
                '{workspaceRoot}/libs/app/tsconfig.json',
                '{workspaceRoot}/libs/app/index.ts',
                '^{projectRoot}/package.json',
                { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
                '{workspaceRoot}/.oxlintrc.json',
                '{projectRoot}/**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}',
                '{projectRoot}/**/*.css',
                '!{projectRoot}/child/**',
                '^{projectRoot}/**/*.css',
                '{projectRoot}/theme.config.ts',
                '{workspaceRoot}/.config/stylelint.config.ts',
                '{workspaceRoot}/libs/stylelint-plugin/**/*.{ts,mts,cts,js,mjs,cjs,json}',
                '{workspaceRoot}/libs/ui/**/*.{ts,mts,cts,js,mjs,cjs,json}',
                { externalDependencies: ['typescript', 'oxlint', 'stylelint'] },
            ],
            metadata: { technologies: ['typescript', 'oxlint', 'stylelint'] },
        });
    });

    it('runs publint and stylelint under one check without tsc when an emitting publishable package lacks oxlint', async ({ workspace }) => {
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

        expect(targetsMatching(graph, '@test/pub', /^check/u)).toStrictEqual(['check']);
        expect(graph.nodes['@test/pub']?.data.targets?.['check']?.options).toStrictEqual({ publint: true, stylelint: { command: ['stylelint', '--config', '../../.config/stylelint.config.ts', '--max-warnings', '0', '**/*.css'], cwd: 'libs/pub', env: { NODE_OPTIONS: '--throw-deprecation' } } });
    });

    it('refuses graph when compiler package does not resolve, naming it', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({ ...ROOT, 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/tsconfig.json': '{"files":["index.ts"]}', 'libs/lib/index.ts': 'export {};' });

        await expect(workspace.graph(plugin, { compiler: '@absent/compiler' })).rejects.toSatisfy(refused(/@absent\/compiler\/async opens no snapshot/u));
    });
});
