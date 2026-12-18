import { spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadConfig } from '@cloudflare/config';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record, String } from 'effect';
import { assert, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIB = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '', 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/decoy.ts': 'export {};\n' };
const LAYERED = {
    '.gitignore': 'dist\n',
    'package.json': '{"name":"root","workspaces":["libs/*"]}',
    'package-lock.json': '',
    'libs/up/package.json': '{"name":"up"}',
    'libs/up/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist","module":"preserve"}}',
    'libs/up/index.ts': 'export const up = (value: number): number => value + 1;\n',
    'libs/up/notes.md': '# up\n',
    'libs/side/package.json': '{"name":"side"}',
    'libs/side/index.ts': 'export const side = 2;\n',
    'libs/down/package.json': '{"name":"down","nx":{"implicitDependencies":["up"]}}',
    'libs/down/tsconfig.json': '{"files":["index.ts"],"references":[{"path":"../up"}],"compilerOptions":{"noEmit":true,"module":"preserve"}}',
    'libs/down/index.ts': "import { side } from '../side/index';\nimport { up } from '../up/index';\nexport const down: string = up(side);\n",
};
const TYPESCRIPT = { 'npm:typescript': { type: 'npm', name: 'npm:typescript', data: { packageName: 'typescript', version: '7.0.0' } } } as const;

const PLUGINS = {
    'node_modules/eslint-plugin-x/package.json': '{"name":"eslint-plugin-x","type":"module","exports":"./index.js"}',
    'node_modules/eslint-plugin-x/index.js': 'export default { meta: { name: "x" }, rules: {} };\n',
    'node_modules/eslint-plugin-y/package.json': '{"name":"eslint-plugin-y","type":"module","exports":"./index.js"}',
    'node_modules/eslint-plugin-y/index.js': 'export default { meta: { name: "y" }, rules: {} };\n',
    'node_modules/eslint-plugin-z/package.json': '{"name":"eslint-plugin-z","type":"module","exports":"./index.js"}',
    'node_modules/eslint-plugin-z/index.js': 'export default { meta: { name: "z" }, rules: {} };\n',
};
const OXLINT = {
    'npm:oxlint': { type: 'npm', name: 'npm:oxlint', data: { packageName: 'oxlint', version: '1.0.0' } },
    'npm:eslint-plugin-x': { type: 'npm', name: 'npm:eslint-plugin-x', data: { packageName: 'eslint-plugin-x', version: '1.0.0' } },
    'npm:eslint-plugin-y': { type: 'npm', name: 'npm:eslint-plugin-y', data: { packageName: 'eslint-plugin-y', version: '1.0.0' } },
    'npm:eslint-plugin-z': { type: 'npm', name: 'npm:eslint-plugin-z', data: { packageName: 'eslint-plugin-z', version: '1.0.0' } },
} as const;
const EDGE = {
    'package.json': '{"name":"root","type":"module","workspaces":["apps/*","libs/*"]}',
    'package-lock.json': '',
    'shared/dates.ts': "export const compatibilityDate = '2026-10-01';\n",
    'libs/up/package.json': '{"name":"up","type":"module"}',
    'libs/up/index.ts': 'export const up = 1;\n',
    'apps/edge/package.json': '{"name":"edge","type":"module","nx":{"implicitDependencies":["up"]}}',
    'apps/edge/cloudflare.config.ts':
        "import { defineConfig, defineWorker } from '@cloudflare/config/public';\nimport { compatibilityDate } from '../../shared/dates.ts';\nimport { name } from './name.ts';\n\nexport default defineConfig({ worker: defineWorker({ name, entrypoint: './worker.ts', compatibilityDate }) });\n",
    'apps/edge/name.ts': "export const name = 'edge';\n",
    'apps/edge/notes.md': '# edge\n',
    'apps/edge/worker.ts': "import { up } from '../../libs/up/index.ts';\nexport default { fetch: () => new Response(String(up)) };\n",
};
const CONFIG_MANIFEST = Option.fromUndefinedOr(findPackageJSON('@cloudflare/config', import.meta.url)).pipe(Option.getOrThrow, pathToFileURL).href;
const EXTERNALS = {
    'npm:@cloudflare/config': { type: 'npm', name: 'npm:@cloudflare/config', data: { packageName: '@cloudflare/config', version: '1.1.1' } },
    'npm:@cloudflare/runtime-types': { type: 'npm', name: 'npm:@cloudflare/runtime-types', data: { packageName: '@cloudflare/runtime-types', version: '1.0.3' } },
} as const;

const ROOT = { 'package.json': '{ "name": "root", "type": "module", "workspaces": ["libs/*"] }', 'package-lock.json': '' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const compiled = (workspace: Workspace, folder: string, ...args: readonly string[]) => {
    const { status, stdout, stderr, error } = spawnSync(...workspace.spawned(join(workspace.root, 'node_modules/.bin/tsc'), [...args, '--pretty', 'false'], { cwd: join(workspace.root, folder), encoding: 'utf-8' }));
    assert(status !== null, error?.message ?? stderr);
    return { status, stdout, stderr };
};

const listed = (workspace: Workspace, folder: string, program: string) => {
    const { stdout, status, stderr } = compiled(workspace, folder, '-p', program, '--listFilesOnly');
    assert.strictEqual(status, 0, stderr || stdout);
    return Iterator.from(String.linesIterator(stdout))
        .filter(String.isNonEmpty)
        .map((file) => relative(workspace.root, file))
        .filter(NxWorkspace.isWorkspacePath)
        .toArray();
};

const graphed = async (workspace: Workspace): Promise<ProjectGraph> => ({ ...(await workspace.graph(plugin)), externalNodes: TYPESCRIPT });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    {
        program: 'include and exclude globs select the files',
        programs: ['tsconfig.json'],
        configs: ['libs/lib/tsconfig.json'],
        unread: ['libs/lib/src/index.spec.ts'],
        files: { 'libs/lib/tsconfig.json': '{"include":["src/**/*.ts"],"exclude":["src/**/*.spec.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/src/index.ts': 'export {};', 'libs/lib/src/index.spec.ts': 'export {};' },
    },
    { program: 'include of parent folder reaches files of another folder', programs: ['tsconfig.json'], configs: ['libs/lib/tsconfig.json'], unread: [], files: { 'libs/lib/tsconfig.json': '{"include":["../shared"],"compilerOptions":{"noEmit":true}}', 'libs/shared/units.ts': 'export {};' } },
    {
        program: 'listed file imports file no files entry names',
        programs: ['tsconfig.json'],
        configs: ['libs/lib/tsconfig.json'],
        unread: [],
        files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true,"module":"preserve"}}', 'libs/lib/index.ts': "export * from './helper';", 'libs/lib/helper.ts': 'export const helper = 1;' },
    },
    {
        program: 'solution tsconfig references programs beside it',
        programs: ['tsconfig.lib.json', 'tsconfig.spec.json'],
        configs: ['libs/lib/tsconfig.json', 'libs/lib/tsconfig.lib.json', 'libs/lib/tsconfig.spec.json'],
        unread: [],
        files: {
            'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.lib.json"},{"path":"./tsconfig.spec.json"}]}',
            'libs/lib/tsconfig.lib.json': '{"include":["src/**/*.ts"],"exclude":["src/**/*.spec.ts"],"compilerOptions":{"composite":true,"noEmit":true}}',
            'libs/lib/tsconfig.spec.json': '{"include":["src/**/*.spec.ts"],"compilerOptions":{"composite":true,"noEmit":true}}',
            'libs/lib/src/index.ts': 'export {};',
            'libs/lib/src/index.spec.ts': 'export {};',
        },
    },
    {
        program: 'tsconfig extends chain of workspace files and workspace package preset',
        programs: ['tsconfig.json'],
        configs: ['libs/lib/tsconfig.json', 'tsconfig.foo.json', 'tsconfig.base.json', 'libs/preset/tsconfig.preset.json'],
        unread: [],
        files: {
            'tsconfig.base.json': '{"compilerOptions":{"strict":true}}',
            'tsconfig.foo.json': '{"extends":"./tsconfig.base.json"}',
            'libs/preset/package.json': '{"name":"@scope/preset"}',
            'libs/preset/tsconfig.preset.json': '{"compilerOptions":{"noEmit":true}}',
            'libs/lib/tsconfig.json': '{"extends":["../../tsconfig.foo.json","@scope/preset/tsconfig.preset.json"],"files":["index.ts"]}',
            'libs/lib/index.ts': 'export {};',
        },
    },
])('hashes every workspace file tsc --listFilesOnly lists and every config it reads, and no other source, when $program', async ({ programs, configs, unread, files }, { workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LIB, ...files });
    mkdirSync(join(workspace.root, 'node_modules/@scope'));
    symlinkSync(join(workspace.root, 'libs/preset'), join(workspace.root, 'node_modules/@scope/preset'), 'dir');
    const graph = await graphed(workspace);

    const read = programs.flatMap((program) => listed(workspace, 'libs/lib', program));
    const plan = await workspace.planned({ graph, project: 'lib', target: 'check--tsc' });
    const hashed = new Set(plan.files);

    expect(read.length).toBeGreaterThan(0);
    expect([...read, ...configs].filter((file) => !hashed.has(file))).toStrictEqual([]);
    expect(['libs/lib/decoy.ts', ...unread].filter((file) => hashed.has(file))).toStrictEqual([]);
});

it('hashes a declaration file tsc reads through a gitignored directory link to a folder outside the workspace, and the task hash follows its content', async ({ workspace, scratch }) => {
    const outside = scratch('nx-outside-');
    writeFileSync(join(outside, 'outside.d.ts'), "declare module 'outside' {\n    export const value: number;\n}\n");
    workspace
        .install(Workspace.typescript)
        .write({ ...LIB, '.gitignore': 'libs/lib/types/outside\n', 'libs/lib/tsconfig.json': '{"include":["*.ts","types/**/*.d.ts"],"compilerOptions":{"noEmit":true,"module":"preserve"}}', 'libs/lib/index.ts': "import { value } from 'outside';\nexport const doubled: number = value * 2;\n" });
    mkdirSync(join(workspace.root, 'libs/lib/types'));
    symlinkSync(outside, join(workspace.root, 'libs/lib/types/outside'), 'dir');
    const hashed = async () => {
        const graph = await graphed(workspace);
        const { files } = await workspace.planned({ graph, project: 'lib', target: 'check--tsc' });
        return { files, hash: await workspace.hashed({ graph, project: 'lib', target: 'check--tsc' }) };
    };

    const before = await hashed();
    writeFileSync(join(outside, 'outside.d.ts'), "declare module 'outside' {\n    export const value: string;\n}\n");
    const after = await hashed();

    expect(listed(workspace, 'libs/lib', 'tsconfig.json')).toContain('libs/lib/types/outside/outside.d.ts');
    expect(before.files).toContain('libs/lib/types/outside/outside.d.ts');
    expect(after.hash).not.toBe(before.hash);
});

it('hashes in build of the root project the tsconfig of each nested project its emitting program references', async ({ workspace }) => {
    workspace
        .install(Workspace.typescript)
        .write({
            ...LIB,
            'tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.node.json"}]}',
            'tsconfig.node.json': '{"files":["tool.ts"],"references":[{"path":"./libs/lib"}],"compilerOptions":{"composite":true,"outDir":"dist/node","module":"preserve"}}',
            'tool.ts': 'export const tool = 1;\n',
            'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist","module":"preserve"}}',
            'libs/lib/index.ts': 'export const lib = 1;\n',
        });
    const graph = await graphed(workspace);

    const { stdout, status, stderr } = compiled(workspace, '.', '--build', '--dry', '--verbose');
    assert.strictEqual(status, 0, stderr || stdout);
    const built = Iterator.from(String.linesIterator(stdout))
        .map(String.trimStart)
        .filter(String.startsWith('* '))
        .map((line) => line.slice(2))
        .toArray();
    const { files } = await workspace.planned({ graph, project: 'root', target: 'build' });
    const hashed = new Set(files);

    expect(built).toContain('libs/lib/tsconfig.json');
    expect(built.filter((config) => !hashed.has(config))).toStrictEqual([]);
});

it('hashes check--tsc of project holding another project again after edit to source inside folder of project.json project nested in its own', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LIB, 'libs/lib/tsconfig.json': '{"include":["**/*.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/sub/project.json': '{"name":"sub"}', 'libs/lib/sub/index.ts': 'export const sub = 1;\n' });
    const before = await workspace.hashed({ graph: await graphed(workspace), project: 'lib', target: 'check--tsc' });

    workspace.write({ 'libs/lib/sub/index.ts': 'export const changed = 2;\n' });
    const after = await workspace.hashed({ graph: await graphed(workspace), project: 'lib', target: 'check--tsc' });

    expect(listed(workspace, 'libs/lib', 'tsconfig.json')).toContain('libs/lib/sub/index.ts');
    expect(after).not.toBe(before);
});

it("hashes the declarations tsc reads in place of a referenced project's sources through its build outputs, each upstream manifest, and sources imported without a reference, and no other upstream file", async ({ workspace }) => {
    workspace.install(Workspace.typescript).write(LAYERED);
    const upstream = compiled(workspace, 'libs/up', '-b');
    assert.strictEqual(upstream.status, 0, upstream.stderr || upstream.stdout);
    const graph = await graphed(workspace);

    const read = listed(workspace, 'libs/down', 'tsconfig.json');
    const { files, depOutputs } = await workspace.planned({ graph, project: 'down', target: 'check--tsc' });

    expect(read).toContain('libs/side/index.ts');
    expect(read.filter((file) => !files.includes(file))).toStrictEqual(['libs/up/dist/index.d.ts']);
    expect(depOutputs).toContain('libs/up/dist/index.d.ts');
    expect(['libs/up/tsconfig.json', 'libs/up/package.json'].filter((file) => !files.includes(file))).toStrictEqual([]);
    expect(['libs/up/index.ts', 'libs/up/notes.md'].filter((file) => files.includes(file))).toStrictEqual([]);
});

it('keeps the check--tsc hash of a referencing project through an upstream body edit tsc emits identical declarations for, and changes it once the declarations change', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write(LAYERED);
    const state = async (edited: Record.ReadonlyRecord<string, string>) => {
        const upstream = compiled(workspace.write(edited), 'libs/up', '-b');
        assert.strictEqual(upstream.status, 0, upstream.stderr || upstream.stdout);
        return {
            hash: await workspace.hashed({ graph: await graphed(workspace), project: 'down', target: 'check--tsc' }),
            declarations: readFileSync(join(workspace.root, 'libs/up/dist/index.d.ts'), 'utf-8'),
            built: readFileSync(join(workspace.root, 'libs/up/dist/tsconfig.tsbuildinfo'), 'utf-8'),
            diagnostics: compiled(workspace, 'libs/down', '-p', 'tsconfig.json'),
        };
    };
    const before = await state({});

    const body = await state({ 'libs/up/index.ts': 'export const up = (value: number): number => value + 2;\n' });
    const signature = await state({ 'libs/up/index.ts': 'export const up = (value: number): string => String(value + 2);\n' });

    expect(before.diagnostics.status).toBeGreaterThan(0);
    expect(before.diagnostics.stdout).toContain('error TS2322');
    expect(body.built).not.toBe(before.built);
    expect({ ...body, built: before.built }).toStrictEqual(before);
    expect({ declarations: signature.declarations === body.declarations, hash: signature.hash === body.hash, diagnostics: signature.diagnostics }).toStrictEqual({ declarations: false, hash: false, diagnostics: { status: 0, stdout: '', stderr: '' } });
});

it.for([
    { field: 'description', named: 'declares', nx: { namedInputs: { manifest: [{ json: '{projectRoot}/package.json', fields: ['name', 'type', 'exports', 'imports', 'main', 'module', 'types', 'typings', 'typesVersions'] }] } }, changes: false },
    { field: 'exports', named: 'declares', nx: { namedInputs: { manifest: [{ json: '{projectRoot}/package.json', fields: ['name', 'type', 'exports', 'imports', 'main', 'module', 'types', 'typings', 'typesVersions'] }] } }, changes: true },
    { field: 'description', named: 'leaves out', nx: {}, changes: true },
])('hashes check--tsc of a dependent apart after an edit to the $field of an upstream manifest where nx.json $named a manifest named input: $changes', async ({ field, nx, changes }, { workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LAYERED, 'nx.json': Formatter.formatJson(nx) });
    const first = await workspace.hashed({ graph: await graphed(workspace), project: 'down', target: 'check--tsc' });

    workspace.write({ 'libs/up/package.json': Formatter.formatJson({ name: 'up', [field]: './edited.js' }) });

    expect((await workspace.hashed({ graph: await graphed(workspace), project: 'down', target: 'check--tsc' })) !== first).toBe(changes);
});

it.for([
    {
        config: 'extended config names plugin file beside itself',
        files: { '.oxlintrc.json': '{"extends":["./lint/base.json"]}', 'lint/base.json': '{"jsPlugins":["./local.mjs"]}', 'lint/local.mjs': 'export default { meta: { name: "local" }, rules: {} };\n' },
        printed: ['./local.mjs'],
        read: ['.oxlintrc.json', 'lint/base.json', 'lint/local.mjs'],
        packages: [],
    },
    { config: 'override names plugin package beside null plugin list', files: { '.oxlintrc.json': '{"jsPlugins":null,"overrides":[{"files":["**/*.ts"],"jsPlugins":["eslint-plugin-x"]}]}' }, printed: ['eslint-plugin-x'], read: ['.oxlintrc.json'], packages: ['npm:eslint-plugin-x'] },
    {
        config: 'JS config exports plugin package and extends config object naming another',
        files: { 'oxlint.config.mts': "export default { jsPlugins: ['eslint-plugin-y'], extends: [{ jsPlugins: ['eslint-plugin-z'] }] };\n" },
        printed: ['eslint-plugin-y', 'eslint-plugin-z'],
        read: ['oxlint.config.mts'],
        packages: ['npm:eslint-plugin-y', 'npm:eslint-plugin-z'],
    },
])('hashes every config file, plugin file, and plugin package oxlint --print-config resolves when $config', async ({ files, printed, read, packages }, { workspace }) => {
    workspace.install(Workspace.typescript, import.meta.resolve('oxlint/package.json')).write({ ...LIB, ...PLUGINS, 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/index.ts': 'export const value = 1;\n', ...files });
    const graph = await workspace.graph(plugin);

    const resolved = spawnSync(...workspace.spawned(join(workspace.root, 'node_modules/.bin/oxlint'), ['--print-config'], { encoding: 'utf-8' }));
    const { files: hashed, external } = await workspace.planned({ graph: { ...graph, externalNodes: { ...TYPESCRIPT, ...OXLINT } }, project: 'lib', target: 'check--oxlint' });

    expect({ status: resolved.status, unprinted: printed.filter((specifier) => !resolved.stdout.includes(`"${specifier}"`)) }).toStrictEqual({ status: 0, unprinted: [] });
    expect({ files: read.filter((file) => !hashed.includes(file)), packages: packages.filter((name) => !external.includes(name)) }).toStrictEqual({ files: [], packages: [] });
});

it('hashes no plugin package of an override whose files match nothing in the project', async ({ workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
        .write({ ...LIB, ...PLUGINS, '.oxlintrc.json': '{"jsPlugins":["eslint-plugin-y"],"overrides":[{"files":["**/other/**/*.ts"],"jsPlugins":["eslint-plugin-x"]}]}', 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/index.ts': 'export const value = 1;\n' });
    const graph = await workspace.graph(plugin);
    const { external } = await workspace.planned({ graph: { ...graph, externalNodes: { ...TYPESCRIPT, ...OXLINT } }, project: 'lib', target: 'check--oxlint' });

    expect(external).toContain('npm:eslint-plugin-y');
    expect(external).not.toContain('npm:eslint-plugin-x');
});

it.for([
    { file: 'libs/stylelint-plugin/plugin.ts', place: 'a workspace package the stylelint config imports', changes: true },
    { file: 'libs/stylelint-plugin/README.md', place: 'that package no import reaches', changes: false },
    { file: 'libs/app/theme.config.ts', place: 'the theme config of the project', changes: true },
])('hashes check--stylelint apart after an edit to $file, $place: $changes', async ({ file, changes }, { workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('stylelint/package.json'))
        .write({
            ...ROOT,
            'libs/stylelint-plugin/package.json': '{ "name": "@test/stylelint-plugin", "type": "module", "exports": { ".": "./plugin.ts" } }',
            'libs/stylelint-plugin/plugin.ts': 'export const Stylelint = { plugins: [] };\n',
            'libs/stylelint-plugin/README.md': '# plugin\n',
            'libs/app/package.json': '{ "name": "@test/app", "type": "module" }',
            'libs/app/page.css': '@layer app { .page { display: block; } }\n',
            'libs/app/theme.config.ts': 'export default {};\n',
            '.config/stylelint.config.ts': "import { Stylelint } from '@test/stylelint-plugin';\n\nexport default { plugins: [...Stylelint.plugins], rules: {} };\n",
        })
        .install(pathToFileURL(join(workspace.root, 'libs/stylelint-plugin/package.json')).href);
    const hashed = async () => workspace.hashed({ graph: await workspace.graph(plugin, { stylelintConfig: '.config/stylelint.config.ts' }), project: '@test/app', target: 'check--stylelint' });
    const first = await hashed();

    writeFileSync(join(workspace.root, file), '\n// edited\n', { flag: 'a' });

    expect((await hashed()) !== first).toBe(changes);
});

it.for([
    { file: 'README.md', contents: '# Guide\n', scanned: false },
    { file: 'bin/.md', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
])('hashes $file only where jscpd scans it under its ignore rule', async ({ file, contents, scanned }, { workspace }) => {
    const config = { minLines: 1, minTokens: 1, format: ['markdown', 'python'], ignore: ['**/*[!/].{md,markdown,mkd}'] };
    const graph = await workspace.write({ ...ROOT, '.jscpd.json': Formatter.formatJson(config), [file]: contents }).graph(plugin, { jscpdConfig: '.jscpd.json' });
    const run = spawnSync(...workspace.spawned('jscpd', ['--fail-on-empty', '--reporters', 'silent', file], { encoding: 'utf-8' }));

    assert.strictEqual(run.status, scanned ? 0 : 1, run.stderr);
    const { files } = await workspace.planned({ graph, target: 'check--jscpd', project: 'root' });

    expect(files.includes(file)).toBe(scanned);
});

it('refuses the graph when the jscpd configuration file is malformed, naming it', async ({ workspace }) => {
    await expect(workspace.write({ ...ROOT, '.jscpd.json': '{not json' }).graph(plugin, { jscpdConfig: '.jscpd.json' })).rejects.toSatisfy(matchError(/^\.jscpd\.json: undecodable/v));
});

it('hashes the files Knip reads, and no file of a framework Knip never loads', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, new URL('../package.json', import.meta.resolve('knip')).href)
        .write({
            ...ROOT,
            '.config/knip.json': '{"ignoreBinaries":["uv"]}',
            '.github/workflows/ci.yml': 'on: push\n',
            'libs/lib/package.json': '{"name":"lib"}',
            'libs/lib/tsconfig.json': '{"include":["*.ts"]}',
            'libs/lib/index.ts': 'export {};',
            'libs/lib/README.md': '# lib',
            'site/page.css': 'a { color: black; }',
            'crates/core/Cargo.toml': '[package]\nname = "core"\n',
            'libs/lib/pyproject.toml': '[project]\nname = "lib"\n',
        })
        .graph(plugin, { knipConfig: '.config/knip.json' });

    const { files } = await workspace.planned({ graph, target: 'check--knip', project: 'root' });

    expect(files.toSorted()).toStrictEqual(['.config/knip.json', '.github/workflows/ci.yml', 'libs/lib/index.ts', 'libs/lib/package.json', 'libs/lib/tsconfig.json', 'package-lock.json', 'package.json']);
});

it('hashes for typegen the files the Cloudflare config imports, and neither the Worker it names nor unrelated files', async ({ workspace }) => {
    const graph = await workspace.install(CONFIG_MANIFEST).write(EDGE).graph(plugin);

    const { dependencies } = await loadConfig(join(workspace.root, 'apps/edge/cloudflare.config.ts'));
    const reported = dependencies
        .values()
        .map((at) => relative(workspace.root, at))
        .filter(NxWorkspace.isWorkspacePath)
        .toArray();
    const { external, files } = await workspace.planned({ graph: { ...graph, externalNodes: EXTERNALS }, project: 'edge', target: 'typegen' });
    const hashed = new Set(files);

    expect(reported).toStrictEqual(expect.arrayContaining(['apps/edge/name.ts', 'shared/dates.ts']));
    expect(reported.filter((at) => !hashed.has(at))).toStrictEqual([]);
    expect(['apps/edge/worker.ts', 'apps/edge/notes.md', 'libs/up/index.ts'].filter((at) => hashed.has(at))).toStrictEqual([]);
    expect(Record.keys(EXTERNALS).filter((name) => !external.includes(name))).toStrictEqual([]);
});

it('hashes typegen apart after an edit to a module the config imports from the folder of a project nested in its own', async ({ workspace }) => {
    workspace
        .install(CONFIG_MANIFEST)
        .write({
            ...EDGE,
            'apps/edge/cloudflare.config.ts':
                "import { defineConfig, defineWorker } from '@cloudflare/config/public';\nimport { compatibilityDate } from '../../shared/dates.ts';\nimport { name } from './name.ts';\nimport { entrypoint } from './sub/entry.ts';\n\nexport default defineConfig({ worker: defineWorker({ name, entrypoint, compatibilityDate }) });\n",
            'apps/edge/sub/project.json': '{"name":"sub"}',
            'apps/edge/sub/entry.ts': "export const entrypoint = './worker.ts';\n",
        });
    const before = await workspace.hashed({ graph: { ...(await workspace.graph(plugin)), externalNodes: EXTERNALS }, project: 'edge', target: 'typegen' });

    const after = await workspace.hashed({ graph: { ...(await workspace.write({ 'apps/edge/sub/entry.ts': "export const entrypoint = './worker.ts';\nexport const unused = 1;\n" }).graph(plugin)), externalNodes: EXTERNALS }, project: 'edge', target: 'typegen' });

    expect(after).not.toBe(before);
});
