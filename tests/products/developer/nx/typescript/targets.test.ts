import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { getExecutorInformation } from '@nx/devkit/internal';
import plugin from '@rasm/nx-typescript';
import { build } from '@rasm/nx-typescript/executors/build/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { assert, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': Formatter.formatJson({ name: 'root', type: 'module', workspaces: ['libs/*', 'libs/*/*'] }), 'package-lock.json': '' };
const OXLINT_PLUGIN_MANIFEST = NxWorkspace.findManifest('@nx/oxlint', join(workspaceRoot, 'package.json'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const program = (outDir?: string) => Formatter.formatJson({ files: ['index.ts'], compilerOptions: outDir === undefined ? { noEmit: true } : { outDir } });

const oxlintPlugin = () => {
    assert(OXLINT_PLUGIN_MANIFEST !== undefined);
    return pathToFileURL(OXLINT_PLUGIN_MANIFEST).href;
};

const lint = (workspace: Workspace) => getExecutorInformation('@nx/oxlint', 'lint', workspace.root, {}).implementationFactory();

const tools = ({ nodes }: ProjectGraph, project: string, target: string) => Record.keys(nodes[project]?.data.targets?.[target]?.configurations ?? {}).toSorted();

// --- [COMPOSITION] ---------------------------------------------------------------------

it('builds the programs a solution lists in reference order', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript)
        .write({
            ...ROOT,
            'libs/lib/package.json': '{"name":"lib"}',
            'libs/lib/index.ts': 'export {};',
            'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.lib.json"},{"path":"./tsconfig.core.json"}]}',
            'libs/lib/tsconfig.lib.json': '{"files":["index.ts"],"references":[{"path":"./tsconfig.core.json"}],"compilerOptions":{"composite":true}}',
            'libs/lib/tsconfig.core.json': '{"files":["core.ts"],"compilerOptions":{"composite":true}}',
            'libs/lib/core.ts': 'export {};',
        })
        .graph(plugin);

    expect(graph.nodes['lib']?.data.targets?.['build']).toMatchObject({
        executor: '@rasm/nx:run',
        options: {
            commands: [
                {
                    executor: '@rasm/nx-typescript:build',
                    options: {
                        commands: [
                            ['tsc', '-p', 'tsconfig.core.json'],
                            ['tsc', '-p', 'tsconfig.lib.json'],
                        ],
                        cwd: 'libs/lib',
                    },
                },
            ],
        },
    });
});

it('builds an emitting project beside a vite config, and type-checks its dependents after that build', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript)
        .write({
            ...ROOT,
            'libs/hybrid/package.json': '{ "name": "hybrid" }',
            'libs/hybrid/tsconfig.json': program('dist'),
            'libs/hybrid/vite.config.ts': 'export default {};\n',
            'libs/hybrid/index.ts': 'export const value = 1;',
            'libs/consumer/package.json': '{ "name": "consumer", "nx": { "implicitDependencies": ["hybrid"] } }',
            'libs/consumer/tsconfig.json': program(),
            'libs/consumer/index.ts': 'export {};',
        })
        .graph(plugin);

    expect(workspace.context({ graph, project: 'consumer', target: 'check' }).taskGraph?.dependencies).toStrictEqual({ 'consumer:check': [{ id: 'hybrid:build' }], 'hybrid:build': [] });
});

it('checks and fixes each project with the checkers its files call for, leaving the stylesheets of a nested project to that project', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), import.meta.resolve('stylelint/package.json'), new URL('../package.json', import.meta.resolve('publint')).href)
        .write({
            ...ROOT,
            '.oxlintrc.json': '{}',
            'libs/stylelint-plugin/package.json': '{ "name": "@test/stylelint-plugin", "type": "module", "exports": { ".": "./plugin.ts" } }',
            'libs/stylelint-plugin/plugin.ts': 'export const Stylelint = { plugins: [] };\n',
            'libs/ui/package.json': '{ "name": "@test/ui", "version": "1.0.0", "type": "module", "exports": { "./theme": "./theme.ts" } }',
            'libs/ui/tsconfig.json': program('dist'),
            'libs/ui/index.ts': 'export {};',
            'libs/ui/theme.ts': 'export const Theme = {};\n',
            'libs/ui/styles.css': '@layer components { .box { display: block; } }\n',
            'libs/app/package.json': '{ "name": "@test/app", "type": "module", "dependencies": { "@test/ui": "workspace:*" } }',
            'libs/app/tsconfig.json': program(),
            'libs/app/index.ts': 'export {};',
            'libs/app/page.css': '@layer app { .page { display: block; } }\n',
            'libs/app/child/package.json': '{ "name": "@test/child", "type": "module" }',
            'libs/app/child/widget.css': '@layer components { .widget { display: block; } }\n',
            'libs/styles-only/package.json': '{ "name": "@test/styles-only", "version": "1.0.0", "type": "module" }',
            'libs/styles-only/tokens.css': '@layer tokens { :root { --a: 1; } }\n',
            'libs/plain/package.json': '{ "name": "@test/plain", "type": "module" }',
            'libs/plain/tsconfig.json': program(),
            'libs/plain/index.ts': 'export {};',
            '.config/stylelint.config.ts': "import { Stylelint } from '@test/stylelint-plugin';\n\nexport default { plugins: [...Stylelint.plugins], rules: {} };\n",
        })
        .install(pathToFileURL(join(workspace.root, 'libs/stylelint-plugin/package.json')).href)
        .graph(plugin, { stylelintConfig: '.config/stylelint.config.ts' });
    const nested: unknown = expect.arrayContaining(['--ignore-pattern', 'child/**']);

    expect(Record.map({ ui: '@test/ui', stylesOnly: '@test/styles-only', plain: '@test/plain' }, (project) => ['check', 'fix'].map((target) => tools(graph, project, target)))).toStrictEqual({
        ui: [
            ['oxlint', 'publint', 'stylelint'],
            ['oxlint', 'stylelint'],
        ],
        stylesOnly: [['publint', 'stylelint'], ['stylelint']],
        plain: [['oxlint', 'typescript'], ['oxlint']],
    });
    expect(graph.nodes['@test/app']?.data.targets?.['check']?.configurations?.['stylelint']).toMatchObject({ commands: [{ command: nested, cwd: 'libs/app' }] });
});

it('fixes with oxlint the scripts of the workspace root that no project owns', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
        .write({ 'package.json': '{ "name": "root", "type": "module" }', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n', 'root.ts': 'export const root = 1;\n', 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/tsconfig.json': program(), 'libs/lib/index.ts': 'export {};\n' })
        .graph(plugin);

    expect(graph.nodes['root']?.data.targets?.['fix']).toMatchObject({ options: { commands: [{ options: { fix: true, lintFilePatterns: ['root.ts'] } }] } });
});

it.for([
    { options: {}, success: true },
    { options: { denyWarnings: true }, success: false },
])('fails the oxlint check on a warning the configuration raises only where its options deny warnings: $success', async ({ options, success }, { workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
        .write({ ...ROOT, 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/tsconfig.json': program(), 'libs/lib/index.ts': 'debugger;\nexport const value = 1;', '.oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'warn' }, options }) });
    const graph = await workspace.graph(plugin);

    await expect(workspace.execute(lint(workspace), { graph, project: 'lib', target: 'check', configuration: 'oxlint' })).resolves.toMatchObject({ success });
});

it('uses the nearest Oxlint warning policy even when an ancestor config has a longer path', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
        .write({
            'package.json': '{"name":"root","workspaces":["a"]}',
            'package-lock.json': '',
            'oxlint.config.mts': 'export default { options: { denyWarnings: false } };',
            'a/package.json': '{"name":"a"}',
            'a/tsconfig.json': program(),
            'a/index.ts': 'debugger;',
            'a/.oxlintrc.json': '{"options":{"denyWarnings":true},"rules":{"no-debugger":"warn"}}',
        })
        .graph(plugin);

    expect(graph.nodes['a']?.data.targets?.['check']?.configurations?.['oxlint']).toMatchObject({ commands: [{ options: { denyWarnings: true } }] });
    await expect(workspace.execute(lint(workspace), { graph, project: 'a', target: 'check', configuration: 'oxlint' })).resolves.toMatchObject({ success: false });
});

it('runs each checker of a project alone under the configuration naming it, with the explicit oxlintConfig', async ({ workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
        .write({
            'package.json': '{"name":"root","workspaces":["libs/*"]}',
            'package-lock.json': '',
            '.config/oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'error' }, options: { denyWarnings: true } }),
            'libs/clean/package.json': '{"name":"clean","private":true}',
            'libs/clean/tsconfig.json': program(),
            'libs/clean/index.ts': 'export const ok: number = 1;\n',
            'libs/lint-bad/package.json': '{"name":"lint-bad"}',
            'libs/lint-bad/tsconfig.json': program(),
            'libs/lint-bad/index.ts': 'debugger;\nexport const value = 1;\n',
            'libs/type-bad/package.json': '{"name":"type-bad"}',
            'libs/type-bad/tsconfig.json': program(),
            'libs/type-bad/index.ts': "export const value: number = 'bad';\n",
        });
    const graph = await workspace.graph(plugin, { oxlintConfig: '.config/oxlintrc.json' });

    const linted = await Promise.all(['clean', 'lint-bad', 'type-bad'].map((project) => workspace.execute(lint(workspace), { graph, project, target: 'check', configuration: 'oxlint' })));

    expect(linted).toMatchObject([{ success: true }, { success: false }, { success: true }]);
    await expect(workspace.execute(build, { graph, project: 'type-bad', target: 'check', configuration: 'typescript' })).rejects.toThrow(/tsc exited/v);
});
