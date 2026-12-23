import { rmSync } from 'node:fs';
import { posix } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const targets = ({ nodes }: ProjectGraph) => Record.map(nodes, ({ data }) => data.targets);

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const ROOT = { 'package.json': '{ "name": "root", "workspaces": ["libs/*", "libs/*/*"] }', 'package-lock.json': '' };
const SOLUTION = { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }', 'tsconfig.base.json': '{ "compilerOptions": { "composite": true } }', 'tsconfig.node.json': '{ "extends": "./tsconfig.base.json", "include": ["**/*.ts"] }' };
const WORKSPACE = { ...ROOT, ...SOLUTION, 'tsconfig.page.json': '{ "extends": "./tsconfig.layer.json", "include": ["**/*.page.ts"] }', 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/concept/index.ts': 'export {};\n', 'libs/bare/package.json': '{ "name": "bare" }' };

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { place: 'in a package the root workspaces cover', root: 'libs/lib', manifest: 'package.json', checked: ['lib'] },
    { place: 'beside a project.json', root: 'apps/app', manifest: 'project.json', checked: ['app'] },
    { place: 'in a package outside the root workspaces', root: 'tools/tool', manifest: 'package.json', checked: ['root'] },
])('type-checks with $checked a TypeScript file $place', async ({ root, manifest, checked }, { workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript)
        .write({ ...ROOT, ...SOLUTION, [posix.join(root, manifest)]: Formatter.formatJson({ name: posix.basename(root) }), [posix.join(root, 'index.ts')]: 'export {};' })
        .graph(plugin);

    expect(Record.keys(Record.filter(graph.nodes, ({ data }) => 'check' in (data.targets ?? {})))).toStrictEqual(checked);
});

it.for([
    { manifest: '{ "name": "lib", "version": "1.0.0" }', state: 'states a version and is public', released: true },
    { manifest: '{ "name": "lib", "version": "1.0.0", "private": true }', state: 'states a version and is private', released: false },
    { manifest: '{ "name": "lib" }', state: 'states no version', released: false },
])('packs, attaches, and releases a package only where its manifest $state', async ({ manifest, released }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, 'nx.json': '{ "release": { "projects": ["tag:release"] } }', 'libs/lib/package.json': manifest }).graph(plugin);
    const { targets: declared = {}, tags = [] } = graph.nodes['lib']?.data ?? {};

    expect(['pack' in declared, 'attach' in declared, tags.includes('release')]).toStrictEqual([released, released, released]);
});

it.for([
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "os": ["darwin"] }' }, constraint: 'names one system', platforms: ['darwin'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "os": ["!win32"] }' }, constraint: 'excludes one system', platforms: ['darwin', 'linux'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib" }' }, constraint: 'is absent', platforms: undefined },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "dependencies": { "mac": "*" } }', 'libs/mac/package.json': '{ "name": "mac", "os": ["darwin"] }' }, constraint: 'is absent while a workspace dependency names one system', platforms: ['darwin'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "os": ["linux"], "devDependencies": { "mac": "*" } }', 'libs/mac/package.json': '{ "name": "mac", "os": ["darwin"] }' }, constraint: 'names a system a dependency excludes', platforms: [] },
])('runs a package on $platforms where its os field $constraint', async ({ manifests, platforms }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...manifests }).graph(plugin);

    expect(graph.nodes['lib']?.data.metadata?.['platforms']).toStrictEqual(platforms);
});

it.for([
    { edit: 'root solution references another runtime', before: {}, files: { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }, { "path": "./tsconfig.page.json" }] }' } },
    { edit: 'missing config a runtime extends appears', before: { 'tsconfig.node.json': '{ "extends": "./tsconfig.page.json", "include": ["**/*.ts"] }' }, files: { 'tsconfig.layer.json': '{ "extends": "./tsconfig.base.json" }' } },
    { edit: 'package without TypeScript files gains one', before: {}, files: { 'libs/bare/index.ts': 'export {};\n' } },
    { edit: 'nested project takes ownership of the files in its folder', before: {}, files: { 'libs/lib/concept/project.json': '{ "name": "nested" }' } },
])('infers from its cache what a cold read infers after a $edit', async ({ before, files }, { workspace }) => {
    workspace.install(Workspace.typescript).write({ ...WORKSPACE, ...before });
    const initial = targets(await workspace.graph(plugin));

    const warm = targets(await workspace.write(files).graph(plugin));
    rmSync(NxWorkspace.dataDirectory(workspace.root), { recursive: true, force: true });
    const cold = targets(await workspace.graph(plugin));

    expect(cold).not.toStrictEqual(initial);
    expect(warm).toStrictEqual(cold);
});

it('reuses its cache across source body edits, even once the compiler stops resolving', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write(WORKSPACE);
    const fresh = targets(await workspace.graph(plugin));

    const cached = targets(await workspace.write({ 'libs/lib/concept/index.ts': 'export const edited = 1;\n', 'node_modules/typescript': null }).graph(plugin));

    expect(fresh['lib']?.['check']).toBeDefined();
    expect(cached).toStrictEqual(fresh);
});

it('refuses the graph naming a compiler package that does not resolve', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write(WORKSPACE);

    await expect(workspace.graph(plugin, { compiler: '@absent/compiler' })).rejects.toSatisfy(matchError(/@absent\/compiler does not resolve/v));
});

it('refuses the graph naming a cloudflare.config.ts that fails to load', async ({ workspace }) => {
    workspace.write({ 'package.json': '{ "name": "root", "type": "module", "workspaces": ["apps/*"] }', 'package-lock.json': '', 'apps/broken/package.json': '{ "name": "broken", "type": "module" }', 'apps/broken/cloudflare.config.ts': "throw new Error('broken on load');\n" });

    await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^apps\/broken\/cloudflare\.config\.ts does not load as a Cloudflare config$/v));
});
