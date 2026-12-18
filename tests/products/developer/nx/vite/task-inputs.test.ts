import { symlinkSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = { vite: '8.0.0', forwarded: '1.0.0', unread: '1.0.0' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, versions: Record.ReadonlyRecord<string, string> = INSTALLED) =>
    workspace.hashed({ graph: { ...graph, externalNodes: Record.mapEntries(versions, (version, name) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }]) }, project: 'web', target: 'build' }, process.env);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace
        .install(import.meta.resolve('vite/package.json'))
        .write({
            'package.json': '{ "name": "repo", "type": "module", "workspaces": ["apps/*", "libs/*"] }',
            'package-lock.json': '{}',
            'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.ts"] } }',
            'tsconfig.base.json': '{ "compilerOptions": { "target": "es2022" } }',
            'tsconfig.shared.json': '{ "extends": "./tsconfig.base.json", "compilerOptions": { "jsx": "react-jsx" } }',
            '.gitignore': '.env*\n',
            'tools/vite/base.ts': "export const outDir = 'dist';\nexport { forwarded } from 'forwarded';\n",
            'libs/plugin/package.json': '{ "name": "plugin", "type": "module", "exports": "./index.js" }',
            'libs/plugin/index.js': "export const named = 'plugin';\n",
            'node_modules/forwarded/package.json': '{ "name": "forwarded", "type": "module", "exports": "./index.js" }',
            'node_modules/forwarded/index.js': 'export const forwarded = 1;\n',
            'apps/web/package.json': '{ "name": "web", "type": "module" }',
            'apps/web/tsconfig.json': '{ "extends": "../../tsconfig.shared.json", "compilerOptions": { "noEmit": true } }',
            'apps/web/index.html': '<!doctype html>\n',
            'apps/web/main.ts': 'export {};\n',
            'apps/web/main.spec.ts': 'export {};\n',
            'apps/web/vite.config.ts': "import { named } from 'plugin';\nimport { outDir } from '../../tools/vite/base.ts';\n\nexport default { build: { outDir }, plugins: [{ name: named }] };\n",
        });
    symlinkSync(join(workspace.root, 'libs/plugin'), join(workspace.root, 'node_modules/plugin'), 'dir');
});

it.for([
    { file: 'a project source file', edit: { 'apps/web/main.ts': 'export const changed = 1;\n' }, changes: true },
    { file: 'a spec file the production input leaves out', edit: { 'apps/web/main.spec.ts': 'export const changed = 1;\n' }, changes: false },
    { file: 'a workspace module the config imports from outside the project', edit: { 'tools/vite/base.ts': "export const outDir = 'dist';\nexport const unused = 1;\n" }, changes: true },
    { file: 'the compilerOptions of a tsconfig its extends chain reaches outside the project', edit: { 'tsconfig.shared.json': '{ "extends": "./tsconfig.base.json", "compilerOptions": { "jsx": "preserve" } }' }, changes: true },
    { file: 'the include list of that tsconfig, which vite build never reads', edit: { 'tsconfig.shared.json': '{ "extends": "./tsconfig.base.json", "compilerOptions": { "jsx": "react-jsx" }, "include": ["src"] }' }, changes: false },
    { file: 'a gitignored dotenv file of envDir', edit: { 'apps/web/.env.production.local': 'VITE_API=https://two.test\n' }, changes: true },
])('hashes the build apart after an edit to $file: $changes', async ({ edit, changes }, { workspace }) => {
    const before = await hashed(workspace, await workspace.graph(plugin));

    const after = await hashed(workspace, await workspace.write(edit).graph(plugin));

    expect(before !== after).toBe(changes);
});

it('hashes the build of a root project apart after an edit to a module its config imports from the folder of another project', async ({ workspace }) => {
    workspace.write({
        'package.json': '{ "name": "web", "type": "module", "workspaces": ["apps/*", "libs/*"], "nx": {} }',
        '.gitignore': '.env*\ntmp\n',
        'apps/web/package.json': '{ "name": "app", "type": "module" }',
        'index.html': '<!doctype html>\n',
        'vite.config.ts': "import { named } from './libs/plugin/index.js';\n\nexport default { plugins: [{ name: named }] };\n",
    });
    const before = await hashed(workspace, await workspace.graph(plugin));

    const after = await hashed(workspace, await workspace.write({ 'libs/plugin/index.js': "export const named = 'plugin';\nexport const unused = 1;\n" }).graph(plugin));

    expect(after).not.toBe(before);
});

it.for([
    { moved: 'vite', changes: true },
    { moved: 'forwarded', changes: true },
    { moved: 'unread', changes: false },
])('hashes the build apart after a release of the installed package $moved: $changes', async ({ moved, changes }, { workspace }) => {
    const graph = await workspace.graph(plugin);

    const [before, after] = await Promise.all([hashed(workspace, graph), hashed(workspace, graph, { ...INSTALLED, [moved]: '9.0.0' })]);

    expect(before !== after).toBe(changes);
});

it.for([
    { variable: 'PUBLIC_API', prefix: 'under', changes: true },
    { variable: 'API', prefix: 'outside', changes: false },
])('hashes the build apart after a change to $variable, $prefix the configured envPrefix: $changes', async ({ variable, changes }, { workspace }) => {
    workspace.write({ 'apps/web/vite.config.ts': "export default { envPrefix: 'PUBLIC_' };\n" });
    vi.stubEnv(variable, 'https://one.test');
    const before = await hashed(workspace, await workspace.graph(plugin));

    vi.stubEnv(variable, 'https://two.test');

    expect((await hashed(workspace, await workspace.graph(plugin))) !== before).toBe(changes);
});
