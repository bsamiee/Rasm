import { symlinkSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option, Record, Struct } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph) => workspace.hashed({ graph, project: 'web', target: 'build' });

const FILES = {
    'package.json': '{ "name": "repo", "type": "module", "workspaces": ["apps/*", "libs/*"] }',
    'package-lock.json': '{}',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"], "production": ["default", "!{projectRoot}/**/*.spec.ts"] } }',
    'tsconfig.base.json': '{ "compilerOptions": { "target": "es2022" } }',
    'tsconfig.shared.json': '{ "extends": "./tsconfig.base.json", "compilerOptions": { "jsx": "react-jsx" } }',
    '.gitignore': '.env*\n',
    'tools/vite/base.ts': "export const outDir = 'dist';\nexport { forwarded } from 'forwarded';\n",
    'libs/plugin/package.json': '{ "name": "plugin", "type": "module", "exports": "./index.js" }',
    'libs/plugin/index.js': "export const named = 'plugin';\n",
    'node_modules/forwarded/package.json': '{ "name": "forwarded", "version": "1.0.0", "type": "module", "exports": "./index.js" }',
    'node_modules/forwarded/index.js': 'export const forwarded = 1;\n',
    'node_modules/unread/package.json': '{ "name": "unread", "version": "1.0.0" }',
    'apps/web/package.json': '{ "name": "web", "type": "module" }',
    'apps/web/tsconfig.json': '{ "extends": "../../tsconfig.shared.json", "compilerOptions": { "noEmit": true } }',
    'apps/web/index.html': '<!doctype html>\n',
    'apps/web/main.ts': 'export {};\n',
    'apps/web/main.spec.ts': 'export {};\n',
    'apps/web/vite.config.ts': "import { named } from 'plugin';\nimport { outDir } from '../../tools/vite/base.ts';\n\nexport default { build: { outDir }, plugins: [{ name: named }] };\n",
};

const it = Workspace.it.extend('hashedBuild', { scope: 'file' }, async ({ fileWorkspace }) => {
    fileWorkspace.install(import.meta.resolve('vite/package.json')).write(FILES);
    symlinkSync(join(fileWorkspace.root, 'libs/plugin'), join(fileWorkspace.root, 'node_modules/plugin'), 'dir');
    const graph = await fileWorkspace.graph(plugin);
    return { workspace: fileWorkspace, graph, before: await hashed(fileWorkspace, graph) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.for<{ readonly file: keyof typeof FILES | 'apps/web/.env.production.local'; readonly role: string; readonly text: string; readonly changes: boolean }>([
    { file: 'apps/web/main.ts', role: 'a project source file', text: 'export const changed = 1;\n', changes: true },
    { file: 'apps/web/main.spec.ts', role: 'a spec file the production input leaves out', text: 'export const changed = 1;\n', changes: false },
    { file: 'tools/vite/base.ts', role: 'a workspace module the config imports from outside the project', text: "export const outDir = 'dist';\nexport const unused = 1;\n", changes: true },
    { file: 'tsconfig.shared.json', role: 'the compilerOptions of a tsconfig its extends chain reaches outside the project', text: '{ "extends": "./tsconfig.base.json", "compilerOptions": { "jsx": "preserve" } }', changes: true },
    { file: 'tsconfig.shared.json', role: 'the include list of that tsconfig, which vite build never reads', text: '{ "extends": "./tsconfig.base.json", "compilerOptions": { "jsx": "react-jsx" }, "include": ["src"] }', changes: false },
    { file: 'apps/web/.env.production.local', role: 'a gitignored dotenv file of envDir', text: 'VITE_API=https://two.test\n', changes: true },
])('hashes the build apart after an edit to $role: $changes', async ({ file, text, changes }, { hashedBuild: { workspace, before } }) => {
    const after = await hashed(workspace, await workspace.write({ [file]: text }).graph(plugin));
    workspace.write({ [file]: Record.get<string, string>(FILES, file).pipe(Option.getOrNull) });

    expect(before !== after).toBe(changes);
});

it('hashes the build of a root project apart after an edit to a module its config imports from the folder of another project', async ({ workspace }) => {
    workspace
        .install(import.meta.resolve('vite/package.json'))
        .write({
            'package-lock.json': '{}',
            'libs/plugin/package.json': FILES['libs/plugin/package.json'],
            'libs/plugin/index.js': FILES['libs/plugin/index.js'],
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
    { packageName: 'vite', changes: true },
    { packageName: 'forwarded', changes: true },
    { packageName: 'unread', changes: false },
])('hashes the build apart after a release of the installed package $packageName: $changes', async ({ packageName, changes }, { hashedBuild: { workspace, graph, before } }) => {
    const after = await hashed(workspace, Workspace.released(graph, { [packageName]: '0.0.1' }));

    expect(before !== after).toBe(changes);
});

it.for([
    { variable: 'PUBLIC_API', prefix: 'under', changes: true },
    { variable: 'API', prefix: 'outside', changes: false },
])('hashes the build apart after a change to $variable, $prefix the configured envPrefix: $changes', async ({ variable, changes }, { workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json')).write({ ...Struct.pick(FILES, ['package.json', 'package-lock.json', 'apps/web/package.json', 'apps/web/index.html']), 'apps/web/vite.config.ts': "export default { envPrefix: 'PUBLIC_' };\n" });
    vi.stubEnv(variable, 'https://one.test');
    const before = await hashed(workspace, await workspace.graph(plugin));

    vi.stubEnv(variable, 'https://two.test');

    expect((await hashed(workspace, await workspace.graph(plugin))) !== before).toBe(changes);
});

it.for([
    { edit: 'the field it names', settings: '{ "engine": "28", "note": "" }', changes: true },
    { edit: 'another field', settings: '{ "engine": "27", "note": "edited" }', changes: false },
])('hashes the build apart after an edit to $edit in a JSON file a Vite plugin declares by field: $changes', async ({ settings, changes }, { workspace }) => {
    workspace
        .install(import.meta.resolve('vite/package.json'))
        .write({
            ...Struct.pick(FILES, ['package.json', 'package-lock.json', 'apps/web/package.json', 'apps/web/index.html']),
            'settings.json': '{ "engine": "27", "note": "" }',
            'apps/web/vite.config.ts': "export default { plugins: [{ name: 'reads', api: { nx: { inputs: [{ json: '{workspaceRoot}/settings.json', fields: ['engine'] }] } } }] };\n",
        });
    const before = await hashed(workspace, await workspace.graph(plugin));

    const after = await hashed(workspace, await workspace.write({ 'settings.json': settings }).graph(plugin));

    expect(before !== after).toBe(changes);
});
