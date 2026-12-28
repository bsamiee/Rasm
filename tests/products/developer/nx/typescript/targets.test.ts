import { rmSync } from 'node:fs';
import { join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { getExecutorInformation } from '@nx/devkit/internal';
import plugin from '@rasm/nx-typescript';
import { buildExecutor } from '@rasm/nx-typescript/executors/build/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { assert, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const ROOT = { 'package.json': Formatter.formatJson({ name: 'root', type: 'module', workspaces: ['libs/*', 'libs/*/*'] }), 'package-lock.json': '' };
const OXLINT_PLUGIN_MANIFEST = NxWorkspace.findManifest('@nx/oxlint', join(workspaceRoot, 'package.json'));

const SOLUTION = { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }', 'tsconfig.node.json': '{ "include": ["**/*.ts"], "compilerOptions": { "composite": true } }' };

const EXTENDED = { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }', 'tsconfig.base.json': '{ "compilerOptions": { "composite": true } }', 'tsconfig.node.json': '{ "extends": "./tsconfig.base.json", "include": ["**/*.ts"] }' };
const WORKSPACE = { ...ROOT, ...EXTENDED, 'tsconfig.page.json': '{ "extends": "./tsconfig.layer.json", "include": ["**/*.page.ts"] }', 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/concept/index.ts': 'export {};\n', 'libs/bare/package.json': '{ "name": "bare" }' };

const inferred = ({ nodes, externalNodes }: ProjectGraph) => ({ externalNodes, targets: Record.map(nodes, ({ data }) => data.targets) });

const oxlintPlugin = () => {
    assert(OXLINT_PLUGIN_MANIFEST !== undefined);
    return pathToFileURL(OXLINT_PLUGIN_MANIFEST).href;
};

const lint = (workspace: Workspace) => getExecutorInformation('@nx/oxlint', 'lint', workspace.root, {}).implementationFactory();

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { place: 'in a package the root workspaces cover', root: 'libs/lib', manifest: 'package.json', checked: ['lib'] },
    { place: 'beside a project.json', root: 'apps/app', manifest: 'project.json', checked: ['app'] },
    { place: 'in a package outside the root workspaces', root: 'tools/tool', manifest: 'package.json', checked: ['root'] },
])('type-checks with $checked a TypeScript file $place', async ({ root, manifest, checked }, { workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript)
        .write({ ...ROOT, ...EXTENDED, [posix.join(root, manifest)]: Formatter.formatJson({ name: posix.basename(root) }), [posix.join(root, 'index.ts')]: 'export {};' })
        .graph(plugin);

    expect(Record.keys(Record.filter(graph.nodes, ({ data }) => 'check' in (data.targets ?? {})))).toStrictEqual(checked);
});

it.for([
    { manifest: '{ "name": "lib", "version": "1.0.0" }', state: 'states a version and is public', released: true },
    { manifest: '{ "name": "lib", "version": "1.0.0", "private": true }', state: 'states a version and is private', released: false },
    { manifest: '{ "name": "lib" }', state: 'states no version', released: false },
])('packs, attaches, and releases a package only where its manifest $state', async ({ manifest, released }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, 'nx.json': '{ "release": { "projects": ["tag:release"] } }', 'libs/lib/package.json': manifest }).graph(plugin);
    const { targets = {}, tags = [] } = graph.nodes['lib']?.data ?? {};

    expect(['pack' in targets, 'attach' in targets, tags.includes('release')]).toStrictEqual([released, released, released]);
});

it.for([
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "os": ["darwin"] }' }, constraint: 'names one system', platforms: ['darwin'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "os": ["!win32"] }' }, constraint: 'excludes one system', platforms: ['darwin', 'linux'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib" }' }, constraint: 'is absent', platforms: undefined },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "dependencies": { "mac": "*" } }', 'libs/mac/package.json': '{ "name": "mac", "os": ["darwin"] }' }, constraint: 'is absent while a workspace dependency names one system', platforms: undefined },
])('runs a package on $platforms where its os field $constraint', async ({ manifests, platforms }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...manifests }).graph(plugin);

    expect(graph.nodes['lib']?.data.metadata?.['platforms']).toStrictEqual(platforms);
});

it.for([
    { edit: 'root solution references another runtime a file of the project is in', before: { 'libs/lib/view.page.ts': 'export {};\n' }, files: { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }, { "path": "./tsconfig.page.json" }] }' } },
    { edit: 'missing config a runtime extends appears', before: { 'tsconfig.node.json': '{ "extends": "./tsconfig.page.json", "include": ["**/*.ts"] }' }, files: { 'tsconfig.layer.json': '{ "extends": "./tsconfig.base.json" }' } },
    {
        edit: 'package preset appears above a nearer package that supplies only its sibling',
        before: {
            'tsconfig.node.json': '{ "extends": "./app/tsconfig.json", "include": ["**/*.ts"] }',
            'app/tsconfig.json': '{ "extends": ["preset/base", "preset/strict"] }',
            'app/node_modules/preset/package.json': '{ "name": "preset" }',
            'app/node_modules/preset/base.json': '{ "compilerOptions": { "composite": true } }',
        },
        files: { 'node_modules/preset/strict.json': '{ "compilerOptions": { "strict": true } }' },
    },
    { edit: 'package without TypeScript files gains one', before: {}, files: { 'libs/bare/index.ts': 'export {};\n' } },
    { edit: 'nested project takes ownership of the files in its folder', before: {}, files: { 'libs/lib/concept/project.json': '{ "name": "nested" }' } },
])('infers from its cache what a cold read infers after a $edit', async ({ before, files }, { workspace }) => {
    workspace.install(Workspace.typescript).write({ ...WORKSPACE, ...before });
    const initial = inferred(await workspace.graph(plugin));

    const warm = inferred(await workspace.write(files).graph(plugin));
    rmSync(NxWorkspace.dataDirectory(workspace.root), { recursive: true, force: true });
    const cold = inferred(await workspace.graph(plugin));

    expect(cold).not.toStrictEqual(initial);
    expect(warm).toStrictEqual(cold);
});

it('reuses its cache across source body edits, even once the compiler stops resolving', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write(WORKSPACE);
    const fresh = inferred(await workspace.graph(plugin));

    const cached = inferred(await workspace.write({ 'libs/lib/concept/index.ts': 'export const edited = 1;\n', 'node_modules/typescript': null }).graph(plugin));

    expect(fresh.targets['lib']?.['check']).toBeDefined();
    expect(cached.targets).toStrictEqual(fresh.targets);
});

it('refuses the graph naming a compiler package that does not resolve', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write(WORKSPACE);

    await expect(workspace.graph(plugin, { compiler: '@absent/compiler' })).rejects.toSatisfy(matchError(/@absent\/compiler does not resolve/v));
});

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
    const nested: unknown = expect.stringContaining("--ignore-pattern 'child/**'");

    expect(
        Record.map({ ui: '@test/ui', stylesOnly: '@test/styles-only', plain: '@test/plain' }, (project) =>
            Record.keys(graph.nodes[project]?.data.targets ?? {})
                .filter((name) => /^(?:check|fix)(?:--|$)/v.test(name))
                .toSorted(),
        ),
    ).toStrictEqual({ ui: ['check', 'check--oxlint', 'check--publint', 'check--stylelint', 'fix', 'fix--oxlint', 'fix--stylelint'], stylesOnly: ['check', 'check--publint', 'check--stylelint', 'fix', 'fix--stylelint'], plain: ['check', 'check--oxlint', 'check--typescript', 'fix'] });
    expect(graph.nodes['@test/app']?.data.targets?.['check--stylelint']?.options).toMatchObject({ command: nested, cwd: 'libs/app' });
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
    await expect(workspace.batch(buildExecutor, { graph, projects: ['type-bad'], target: 'check--typescript' })).resolves.toMatchObject({ 'type-bad:check--typescript': { success: false } });
});
