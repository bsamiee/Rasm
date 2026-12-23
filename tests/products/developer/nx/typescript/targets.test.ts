import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { getExecutorInformation } from '@nx/devkit/internal';
import plugin from '@rasm/nx-typescript';
import { build } from '@rasm/nx-typescript/executors/build/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { assert, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const ROOT = { 'package.json': Formatter.formatJson({ name: 'root', type: 'module', workspaces: ['libs/*', 'libs/*/*'] }), 'package-lock.json': '' };
const OXLINT_PLUGIN_MANIFEST = NxWorkspace.findManifest('@nx/oxlint', join(workspaceRoot, 'package.json'));

const SOLUTION = { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }', 'tsconfig.node.json': '{ "include": ["**/*.ts"], "compilerOptions": { "composite": true } }' };

const oxlintPlugin = () => {
    assert(OXLINT_PLUGIN_MANIFEST !== undefined);
    return pathToFileURL(OXLINT_PLUGIN_MANIFEST).href;
};

const lint = (workspace: Workspace) => getExecutorInformation('@nx/oxlint', 'lint', workspace.root, {}).implementationFactory();

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { manifest: '{ "name": "lib", "version": "1.0.0" }', state: 'published', target: 'build', output: 'libs/lib/dist' },
    { manifest: '{ "name": "lib", "version": "1.0.0", "private": true }', state: 'private', target: 'check--typescript', output: '.cache/tsc/lib/dist' },
])('compiles a $state package in $target alone, ahead of the check of its dependents', async ({ manifest, target, output }, { workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript)
        .write({
            ...ROOT,
            ...SOLUTION,
            'libs/lib/package.json': manifest,
            'libs/lib/index.ts': 'export const value = 1;',
            'libs/lib/vite.config.ts': 'export default {};\n',
            'libs/consumer/package.json': '{ "name": "consumer", "dependencies": { "lib": "workspace:*" }, "nx": { "implicitDependencies": ["lib"] } }',
            'libs/consumer/index.ts': 'export {};',
        })
        .graph(plugin);
    const compiled = `lib:${target}`;

    expect(workspace.context({ graph, project: 'consumer', target: 'check' }).taskGraph?.dependencies).toStrictEqual({ 'consumer:check': [{ id: 'consumer:check--typescript' }], 'consumer:check--typescript': [{ id: compiled }], [compiled]: [] });
    expect(['build', 'check--typescript'].filter((name) => graph.nodes['lib']?.data.targets?.[name]?.executor === '@rasm/nx-typescript:build')).toStrictEqual([target]);
    expect(Workspace.outputs({ graph, project: 'lib', target })).toStrictEqual([output]);
});

it('checks and fixes each project with the checkers its files call for, leaving the stylesheets of a nested project to that project', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), import.meta.resolve('stylelint/package.json'), new URL('../package.json', import.meta.resolve('publint')).href)
        .write({
            ...ROOT,
            ...SOLUTION,
            '.oxlintrc.json': '{}',
            'libs/stylelint-plugin/package.json': '{ "name": "@test/stylelint-plugin", "type": "module", "exports": { ".": "./plugin.ts" } }',
            'libs/stylelint-plugin/plugin.ts': 'export const Stylelint = { plugins: [] };\n',
            'libs/ui/package.json': '{ "name": "@test/ui", "version": "1.0.0", "type": "module", "exports": { "./theme": "./theme.ts" } }',
            'libs/ui/index.ts': 'export {};',
            'libs/ui/theme.ts': 'export const Theme = {};\n',
            'libs/ui/styles.css': '@layer components { .box { display: block; } }\n',
            'libs/app/package.json': '{ "name": "@test/app", "type": "module", "dependencies": { "@test/ui": "workspace:*" } }',
            'libs/app/index.ts': 'export {};',
            'libs/app/page.css': '@layer app { .page { display: block; } }\n',
            'libs/app/child/package.json': '{ "name": "@test/child", "type": "module" }',
            'libs/app/child/widget.css': '@layer components { .widget { display: block; } }\n',
            'libs/styles-only/package.json': '{ "name": "@test/styles-only", "version": "1.0.0", "type": "module" }',
            'libs/styles-only/tokens.css': '@layer tokens { :root { --a: 1; } }\n',
            'libs/plain/package.json': '{ "name": "@test/plain", "type": "module" }',
            'libs/plain/index.ts': 'export {};',
            '.config/stylelint.config.ts': "import { Stylelint } from '@test/stylelint-plugin';\n\nexport default { plugins: [...Stylelint.plugins], rules: {} };\n",
        })
        .install(pathToFileURL(join(workspace.root, 'libs/stylelint-plugin/package.json')).href)
        .graph(plugin, { stylelintConfig: '.config/stylelint.config.ts' });
    const nested: unknown = expect.arrayContaining(['--ignore-pattern', 'child/**']);

    expect(
        Record.map({ ui: '@test/ui', stylesOnly: '@test/styles-only', plain: '@test/plain' }, (project) =>
            Record.keys(graph.nodes[project]?.data.targets ?? {})
                .filter((name) => /^(?:check|fix)(?:--|$)/v.test(name))
                .toSorted(),
        ),
    ).toStrictEqual({ ui: ['check', 'check--oxlint', 'check--publint', 'check--stylelint', 'fix', 'fix--oxlint', 'fix--stylelint'], stylesOnly: ['check', 'check--publint', 'check--stylelint', 'fix', 'fix--stylelint'], plain: ['check', 'check--oxlint', 'check--typescript', 'fix'] });
    expect(graph.nodes['@test/app']?.data.targets?.['check--stylelint']?.options).toMatchObject({ commands: [nested], cwd: 'libs/app' });
});

it('fixes with oxlint the scripts of the workspace root that no project owns', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
        .write({ ...SOLUTION, 'package.json': '{ "name": "root", "type": "module" }', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n', 'root.ts': 'export const root = 1;\n', 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/index.ts': 'export {};\n' })
        .graph(plugin);

    expect(graph.nodes['root']?.data.targets?.['fix--oxlint']).toMatchObject({ options: { fix: true, lintFilePatterns: ['root.ts'] } });
});

it.for([
    { options: {}, success: true },
    { options: { denyWarnings: true }, success: false },
])('fails the oxlint check on a warning the configuration raises only where its options deny warnings: $success', async ({ options, success }, { workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
        .write({ ...ROOT, ...SOLUTION, 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/index.ts': 'debugger;\nexport const value = 1;', '.oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'warn' }, options }) });
    const graph = await workspace.graph(plugin);

    await expect(workspace.execute(lint(workspace), { graph, project: 'lib', target: 'check--oxlint' })).resolves.toMatchObject({ success });
});

it('uses the nearest Oxlint warning policy even when an ancestor config has a longer path', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
        .write({
            ...SOLUTION,
            'package.json': '{"name":"root","workspaces":["a"]}',
            'package-lock.json': '',
            'oxlint.config.mts': 'export default { options: { denyWarnings: false } };',
            'a/package.json': '{"name":"a"}',
            'a/index.ts': 'debugger;',
            'a/.oxlintrc.json': '{"options":{"denyWarnings":true},"rules":{"no-debugger":"warn"}}',
        })
        .graph(plugin);

    expect(graph.nodes['a']?.data.targets?.['check--oxlint']?.options).toMatchObject({ denyWarnings: true });
    await expect(workspace.execute(lint(workspace), { graph, project: 'a', target: 'check--oxlint' })).resolves.toMatchObject({ success: false });
});

it('runs each checker of a project alone under its own target, with the explicit oxlintConfig', async ({ workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'), oxlintPlugin())
        .write({
            ...SOLUTION,
            'package.json': '{"name":"root","workspaces":["libs/*"]}',
            'package-lock.json': '',
            '.config/oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'error' }, options: { denyWarnings: true } }),
            'libs/clean/package.json': '{"name":"clean","private":true}',
            'libs/clean/index.ts': 'export const ok: number = 1;\n',
            'libs/lint-bad/package.json': '{"name":"lint-bad"}',
            'libs/lint-bad/index.ts': 'debugger;\nexport const value = 1;\n',
            'libs/type-bad/package.json': '{"name":"type-bad"}',
            'libs/type-bad/index.ts': "export const value: number = 'bad';\n",
        });
    const graph = await workspace.graph(plugin, { oxlintConfig: '.config/oxlintrc.json' });

    const linted = await Promise.all(['clean', 'lint-bad', 'type-bad'].map((project) => workspace.execute(lint(workspace), { graph, project, target: 'check--oxlint' })));

    expect(linted).toMatchObject([{ success: true }, { success: false }, { success: true }]);
    await expect(workspace.batch(build, { graph, projects: ['type-bad'], target: 'check--typescript' })).resolves.toMatchObject({ 'type-bad:check--typescript': { success: false } });
});
