import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import plugin from '@rasm/nx-typescript';
import { buildExecutor } from '@rasm/nx-typescript/executors/build/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Record, String } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const RUNTIMES = {
    'package.json': '{ "name": "root", "type": "module", "workspaces": ["libs/*"] }',
    'package-lock.json': '',
    'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.server.json" }, { "path": "./tsconfig.page.json" }] }',
    'tsconfig.base.json': '{ "compilerOptions": { "composite": true, "emitDeclarationOnly": true, "declarationDir": "${configDir}/.cache/types", "module": "nodenext" } }',
    'tsconfig.server.json': '{ "extends": "./tsconfig.base.json", "compilerOptions": { "lib": ["esnext"] }, "include": ["libs", "*.ts"], "exclude": ["**/*.page.ts", "**/dist"] }',
    'tsconfig.page.json': '{ "extends": "./tsconfig.base.json", "compilerOptions": { "lib": ["esnext", "dom"] }, "include": ["libs/**/*.page.ts", "libs/**/*.shared.ts"], "exclude": ["**/dist"] }',
    'libs/lib/package.json': '{ "name": "lib", "version": "1.0.0", "type": "module" }',
};

const runtimes = (workspace: Workspace) => workspace.install(Workspace.typescript).write(RUNTIMES);
const codes = ({ terminalOutput }: { readonly terminalOutput: string }) =>
    Iterator.from(String.linesIterator(terminalOutput))
        .flatMap((line) => Array.fromNullishOr(/^(?<file>[^\s\(]+)\([\d,]+\): error (?<code>TS\d+)/v.exec(line)?.groups))
        .map(({ file, code }) => [file, code])
        .toArray();

// --- [TESTS] ---------------------------------------------------------------------------

it('replaces the outDir of a project with the JavaScript and declarations of its sources, and writes nothing else', async ({ workspace }) => {
    runtimes(workspace).write({
        'libs/lib/index.ts': "import { nested } from './concept/nested.js';\n\nexport const value: number = nested;\n",
        'libs/lib/concept/nested.ts': 'export const nested = 1;\n',
        'libs/lib/view.page.ts': 'export const title = document.title;\n',
        'libs/lib/ambient.d.ts': 'declare const ambient: string;\n',
        'libs/lib/dist/retired.js': 'export const retired = 1;\n',
    });
    const graph = await workspace.graph(plugin);
    const before = workspace.files('node_modules', '.cache');

    const { 'lib:build': result } = await workspace.batch(buildExecutor, { graph, projects: ['lib'], target: 'build' });

    const after = workspace.files('node_modules', '.cache');

    expect(result).toMatchObject({ success: true, terminalOutput: '' });
    expect([...before.difference(after)]).toStrictEqual(['libs/lib/dist/retired.js']);
    expect([...after.difference(before)].toSorted()).toStrictEqual(['libs/lib/dist/concept/nested.d.ts', 'libs/lib/dist/concept/nested.js', 'libs/lib/dist/index.d.ts', 'libs/lib/dist/index.js', 'libs/lib/dist/view.page.d.ts', 'libs/lib/dist/view.page.js']);
    expect([...after.difference(before).difference(workspace.cached({ graph, project: 'lib', target: 'build' }))]).toStrictEqual([]);
    expect(readFileSync(join(workspace.root, 'libs/lib/dist/index.d.ts'), 'utf-8')).toBe('export declare const value: number;\n');
});

it.for([
    { file: 'index.ts', text: 'export const title = document.title;\n', listed: 'by a runtime without that global', reported: ['TS2584'] },
    { file: 'view.page.ts', text: 'export const title = document.title;\n', listed: 'by the runtime holding that global', reported: [] },
    { file: 'both.shared.ts', text: 'export const title = document.title;\n', listed: 'by two runtimes, one without that global', reported: ['TS2584'] },
    { file: 'both.shared.ts', text: "export const count: number = 'text';\n", listed: 'by two runtimes, failing under each', reported: ['TS2322'] },
    { file: 'index.ts', text: "export { title } from './view.page.js';\n", listed: 'by a runtime that references none holding the file it imports', reported: ['TS6307'] },
])('reports $reported once for $file listed $listed', async ({ file, text, reported }, { workspace }) => {
    const path = join('libs/lib', file);
    const graph = await runtimes(workspace)
        .write({ 'libs/lib/view.page.ts': 'export const title: string = document.title;\n', [path]: text })
        .graph(plugin);

    const { 'lib:build': checked } = await workspace.batch(buildExecutor, { graph, projects: ['lib'], target: 'build' });

    expect({ success: checked?.success, reported: codes(checked ?? { terminalOutput: '' }) }).toStrictEqual({ success: reported.length === 0, reported: reported.map((code) => [path, code]) });
});

it('gives each project of a batch its own result, and publishes only those without a diagnostic', async ({ workspace }) => {
    const graph = await runtimes(workspace)
        .write({
            'libs/lib/package.json': '{ "name": "lib", "version": "1.0.0", "type": "module", "exports": { "./*": "./*.ts" } }',
            'libs/lib/index.ts': "export const value: number = 'text';\n",
            'libs/lib/dist/index.js': 'export const value = 1;\n',
            'libs/next/package.json': '{ "name": "next", "version": "1.0.0", "type": "module" }',
            'libs/next/index.ts': "import { value } from 'lib/index';\n\nexport const next: number = value;\n",
        })
        .install(pathToFileURL(join(workspace.root, 'libs/lib/package.json')).href)
        .graph(plugin);

    const results = await workspace.batch(buildExecutor, { graph, projects: ['lib', 'next'], target: 'build' });

    expect([codes(results['lib:build'] ?? { terminalOutput: '' }), results['next:build']]).toMatchObject([[['libs/lib/index.ts', 'TS2322']], { success: true, terminalOutput: '' }]);
    expect([readFileSync(join(workspace.root, 'libs/lib/dist/index.js'), 'utf-8'), existsSync(join(workspace.root, 'libs/next/dist/index.js'))]).toStrictEqual(['export const value = 1;\n', true]);
});

it('checks a dependent against the declarations its dependency wrote, not the sources behind them', async ({ workspace }) => {
    const graph = await runtimes(workspace)
        .write({
            'libs/lib/package.json': '{ "name": "lib", "version": "1.0.0", "type": "module", "exports": { "./*": "./*.ts" } }',
            'libs/lib/index.ts': 'export const value = 1;\n',
            'libs/lib/dist/index.d.ts': 'export declare const value: string;\n',
            'libs/next/package.json': '{ "name": "next", "version": "1.0.0", "type": "module", "nx": { "implicitDependencies": ["lib"] } }',
            'libs/next/index.ts': "import { value } from 'lib/index';\n\nexport const next: string = value;\n",
        })
        .install(pathToFileURL(join(workspace.root, 'libs/lib/package.json')).href)
        .graph(plugin);

    await expect(workspace.batch(buildExecutor, { graph, projects: ['next'], target: 'build' })).resolves.toMatchObject({ 'next:build': { success: true, terminalOutput: '' } });
});

it('gives a project the ambient declarations of the packages it depends on, and of no other package', async ({ workspace }) => {
    const reader = { 'index.ts': "import { data } from 'virtual:data';\n\nexport const read: string = data;\n" };
    const graph = await runtimes(workspace)
        .write({
            'libs/lib/package.json': '{ "name": "lib", "type": "module" }',
            'libs/lib/index.ts': reader['index.ts'],
            'libs/host/package.json': '{ "name": "host", "type": "module" }',
            'libs/host/client.d.ts': "declare module 'virtual:data' {\n    export const data: string;\n}\n",
            'libs/next/package.json': '{ "name": "next", "type": "module", "nx": { "implicitDependencies": ["host"] } }',
            'libs/next/index.ts': reader['index.ts'],
        })
        .graph(plugin);

    const results = await workspace.batch(buildExecutor, { graph, projects: ['lib', 'next'], target: 'check--typescript' });

    expect([codes(results['lib:check--typescript'] ?? { terminalOutput: '' }), results['next:check--typescript']?.success]).toStrictEqual([[['libs/lib/index.ts', 'TS2307']], true]);
});

it('checks with the root project the listed files outside every TypeScript package', async ({ workspace }) => {
    const graph = await runtimes(workspace).write({ 'tool.ts': "export const tool: number = 'text';\n", 'libs/lib/index.ts': "export const value: number = 'text';\n", 'libs/loose/script.ts': "export const loose: number = 'text';\n" }).graph(plugin);

    const { 'root:check--typescript': checked } = await workspace.batch(buildExecutor, { graph, projects: ['root'], target: 'check--typescript' });

    expect(codes(checked ?? { terminalOutput: '' })).toStrictEqual([
        ['libs/loose/script.ts', 'TS2322'],
        ['tool.ts', 'TS2322'],
    ]);
});

it('writes the declarations of a private package alone, outside its folder', async ({ workspace }) => {
    const graph = await runtimes(workspace).write({ 'libs/lib/package.json': '{ "name": "lib", "type": "module" }', 'libs/lib/concept/index.ts': 'export const value = 1;\n' }).graph(plugin);
    const before = workspace.files('node_modules', '.cache/nx');

    await expect(workspace.batch(buildExecutor, { graph, projects: ['lib'], target: 'check--typescript' })).resolves.toMatchObject({ 'lib:check--typescript': { success: true } });

    expect([...workspace.files('node_modules', '.cache/nx').difference(before)]).toStrictEqual(['.cache/tsc/lib/dist/concept/index.d.ts']);
});

it('holds back the dependents of a package with a diagnostic, and reports every other project', async ({ workspace }) => {
    const graph = await runtimes(workspace)
        .write({
            'libs/lib/index.ts': "export const value: number = 'text';\n",
            'libs/next/package.json': '{ "name": "next", "version": "1.0.0", "type": "module", "dependencies": { "lib": "workspace:*" }, "nx": { "implicitDependencies": ["lib"] } }',
            'libs/next/index.ts': 'export const next = 1;\n',
            'libs/apart/package.json': '{ "name": "apart", "version": "1.0.0", "type": "module" }',
            'libs/apart/index.ts': 'export const apart = 1;\n',
        })
        .graph(plugin);

    const results = await workspace.batch(buildExecutor, { graph, projects: ['lib', 'next', 'apart'], target: 'build' });

    expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'lib:build': false, 'apart:build': true });
});
