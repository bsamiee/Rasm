import { rmSync } from 'node:fs';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{ "name": "root", "workspaces": ["libs/*", "libs/*/*"] }', 'package-lock.json': '' };
const CHECKED = '{ "files": ["index.ts"], "compilerOptions": { "noEmit": true } }';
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

const targets = ({ nodes }: ProjectGraph) => Record.map(nodes, ({ data }) => data.targets);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { place: 'beside a package.json the root workspaces cover', files: { 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' }, checked: ['lib'] },
    { place: 'beside a project.json', files: { 'apps/app/project.json': '{ "name": "app" }', 'apps/app/tsconfig.json': CHECKED, 'apps/app/index.ts': 'export {};' }, checked: ['app'] },
    { place: 'beside a package.json outside the root workspaces', files: { 'tools/tool/package.json': '{ "name": "tool" }', 'tools/tool/tsconfig.json': CHECKED, 'tools/tool/index.ts': 'export {};' }, checked: [] },
    {
        place: 'at the workspace root, as a solution referencing the programs of other projects alone',
        files: { 'tsconfig.json': '{ "files": [], "references": [{ "path": "./libs/lib" }] }', 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/tsconfig.json': CHECKED, 'libs/lib/index.ts': 'export {};' },
        checked: ['lib'],
    },
])('type-checks $checked for a tsconfig.json $place', async ({ files, checked }, { workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript)
        .write({ ...ROOT, ...files })
        .graph(plugin);

    expect(Record.keys(Record.filter(graph.nodes, ({ data }) => 'check--tsc' in (data.targets ?? {})))).toStrictEqual(checked);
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
    { manifests: { 'libs/lib/package.json': '{ "name": "lib" }' }, constraint: 'is absent', platforms: ['darwin', 'linux', 'win32'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "dependencies": { "mac": "*" } }', 'libs/mac/package.json': '{ "name": "mac", "os": ["darwin"] }' }, constraint: 'is absent while a workspace dependency names one system', platforms: ['darwin'] },
    { manifests: { 'libs/lib/package.json': '{ "name": "lib", "os": ["linux"], "devDependencies": { "mac": "*" } }', 'libs/mac/package.json': '{ "name": "mac", "os": ["darwin"] }' }, constraint: 'names a system a dependency excludes', platforms: [] },
])('runs a package on $platforms where its os field $constraint', async ({ manifests, platforms }, { workspace }) => {
    const graph = await workspace.write({ ...ROOT, ...manifests }).graph(plugin);
    const { metadata: { platforms: declared = [] } = {} } = graph.nodes['lib']?.data ?? {};

    expect(declared).toStrictEqual(platforms);
});

it.for([
    { edit: 'missing tsconfig another folder references appears', before: { 'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.one.json"},{"path":"./tsconfig.four.json"}]}' }, files: { 'libs/shared/tsconfig.four.json': '{"files":["index.ts"]}' } },
    { edit: 'listed file starts importing file no files entry names', before: {}, files: { 'apps/app/helper.ts': "export * from './extra';\n", 'apps/app/extra.ts': 'export const extra = 2;\n' } },
    { edit: 'tsconfig another folder holds references another program', before: {}, files: { 'libs/shared/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.two.json"}]}' } },
    {
        edit: 'nested project takes ownership of referenced program',
        before: { 'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./src/tsconfig.lib.json"}]}', 'libs/lib/src/tsconfig.lib.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}' },
        files: { 'libs/lib/src/project.json': '{"name":"nested"}' },
    },
    { edit: 'extended base config turns emitting on', before: {}, files: { 'tsconfig.base.json': '{"compilerOptions":{"strict":true,"outDir":"dist"}}' } },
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

    const cached = targets(await workspace.write({ 'libs/lib/src/index.ts': 'export const edited = 1;\n', 'node_modules/typescript': null }).graph(plugin));

    expect([fresh['app']?.['check--tsc'], fresh['lib']?.['check--tsc']]).not.toContain(undefined);
    expect(cached).toStrictEqual(fresh);
});

it('refuses the graph naming a compiler package that does not resolve', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write({ ...ROOT, 'libs/lib/package.json': '{ "name": "lib" }', 'libs/lib/tsconfig.json': '{ "files": ["index.ts"] }', 'libs/lib/index.ts': 'export {};' });

    await expect(workspace.graph(plugin, { compiler: '@absent/compiler' })).rejects.toSatisfy(matchError(/@absent\/compiler does not resolve/v));
});

it('refuses the graph naming a cloudflare.config.ts that fails to load', async ({ workspace }) => {
    workspace.write({ 'package.json': '{ "name": "root", "type": "module", "workspaces": ["apps/*"] }', 'package-lock.json': '', 'apps/broken/package.json': '{ "name": "broken", "type": "module" }', 'apps/broken/cloudflare.config.ts': "throw new Error('broken on load');\n" });

    await expect(workspace.graph(plugin)).rejects.toSatisfy(matchError(/^apps\/broken\/cloudflare\.config\.ts does not load as a Cloudflare config$/v));
});
