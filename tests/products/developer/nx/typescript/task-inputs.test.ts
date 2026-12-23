import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadConfig } from '@cloudflare/config';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { build } from '@rasm/nx-typescript/executors/build/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Option, Record } from 'effect';
import { assert, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const LIB = {
    'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }',
    'tsconfig.node.json': '{ "include": ["libs"], "compilerOptions": { "composite": true, "module": "preserve" } }',
    'package.json': '{"name":"root","workspaces":["libs/*"]}',
    'package-lock.json': '',
    'libs/lib/package.json': '{"name":"lib"}',
};
const LAYERED = {
    ...LIB,
    'tsconfig.node.json': '{ "extends": ["./tsconfig.base.json", "preset/tsconfig.preset.json"], "include": ["libs"] }',
    'tsconfig.base.json': '{ "compilerOptions": { "composite": true, "module": "preserve" } }',
    'libs/preset/package.json': '{ "name": "preset" }',
    'libs/preset/tsconfig.preset.json': '{ "compilerOptions": { "allowUnreachableCode": false } }',
    'libs/base/package.json': '{ "name": "base", "exports": { "./*": "./*.ts" } }',
    'libs/base/size.json': '{ "width": 1 }',
    'libs/base/client.d.ts': 'declare const client: string;\n',
    'libs/base/index.ts': "import size from './size.json';\n\nexport const width: number = size.width;\n",
    'libs/base/notes.md': '# base\n',
    'libs/up/package.json': '{ "name": "up", "exports": { "./*": "./*.ts" }, "dependencies": { "base": "workspace:*" }, "nx": { "implicitDependencies": ["base"] } }',
    'libs/up/index.ts': "import { width } from 'base/index';\n\nexport const up = (value: number): number => value + width;\n",
    'libs/lib/package.json': '{ "name": "lib", "dependencies": { "up": "workspace:*" }, "nx": { "implicitDependencies": ["up"] } }',
    'libs/lib/client.d.ts': 'declare const local: string;\n',
    'libs/lib/index.ts': "import { up } from 'up/index';\n\nexport const lib: number = up(1);\n",
    'libs/apart/package.json': '{ "name": "apart" }',
    'libs/apart/index.ts': 'export const apart = 1;\n',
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

const layered = (workspace: Workspace) =>
    workspace
        .install(Workspace.typescript)
        .write(LAYERED)
        .install(...['preset', 'base', 'up'].map((name) => pathToFileURL(join(workspace.root, 'libs', name, 'package.json')).href));
const graphed = async (workspace: Workspace): Promise<ProjectGraph> => ({ ...(await workspace.graph(plugin)), externalNodes: TYPESCRIPT });

// --- [TESTS] ---------------------------------------------------------------------------

it('hashes the sources and configs a project compiles under, the declarations its dependencies write at any depth, and no source of another project', async ({ workspace }) => {
    layered(workspace);
    const graph = await graphed(workspace);
    await workspace.batch(build, { graph, projects: ['base', 'up'], target: 'check--typescript' });

    const { files, depOutputs } = await workspace.planned({ graph, project: 'lib', target: 'check--typescript' });

    expect(['libs/lib/index.ts', 'libs/lib/client.d.ts', 'libs/base/client.d.ts', 'libs/up/package.json', 'tsconfig.json', 'tsconfig.node.json', 'tsconfig.base.json', 'libs/preset/tsconfig.preset.json'].filter((file) => !files.includes(file))).toStrictEqual([]);
    expect(files.filter((file) => /^libs\/(?:apart|base|up)\/.*(?<!\.d)\.(?:md|ts)$/v.test(file))).toStrictEqual([]);
    expect(depOutputs.toSorted()).toStrictEqual(['.cache/tsc/base/dist/index.d.ts', '.cache/tsc/up/dist/index.d.ts']);
});

it.for([
    { edit: 'a body', text: "import size from './size.json';\n\nexport const width: number = size.width * 2;\n", changes: false },
    { edit: 'an exported type', text: "import size from './size.json';\n\nexport const width: number | undefined = size.width;\n", changes: true },
])('hashes check of a dependent apart after an edit to $edit two packages up: $changes', async ({ text, changes }, { workspace }) => {
    const hashed = async () => {
        const graph = await graphed(workspace);
        await workspace.batch(build, { graph, projects: ['base'], target: 'check--typescript' });
        return workspace.hashed({ graph, project: 'lib', target: 'check--typescript' });
    };
    layered(workspace);
    const first = await hashed();

    workspace.write({ 'libs/base/index.ts': text });

    expect((await hashed()) !== first).toBe(changes);
});

it.for([
    { field: 'description', named: 'declares', nx: { namedInputs: { manifest: [{ json: '{projectRoot}/package.json', fields: ['name', 'type', 'exports', 'imports', 'main', 'module', 'types', 'typings', 'typesVersions'] }] } }, changes: false },
    { field: 'exports', named: 'declares', nx: { namedInputs: { manifest: [{ json: '{projectRoot}/package.json', fields: ['name', 'type', 'exports', 'imports', 'main', 'module', 'types', 'typings', 'typesVersions'] }] } }, changes: true },
    { field: 'description', named: 'leaves out', nx: {}, changes: true },
])('hashes check of a dependent apart after an edit to the $field of an upstream manifest where nx.json $named a manifest named input: $changes', async ({ field, nx, changes }, { workspace }) => {
    layered(workspace).write({ 'nx.json': Formatter.formatJson(nx) });
    const hashed = async () => workspace.hashed({ graph: await graphed(workspace), project: 'lib', target: 'check--typescript' });
    const first = await hashed();

    workspace.write({ 'libs/up/package.json': Formatter.formatJson({ name: 'up', dependencies: { base: 'workspace:*' }, nx: { implicitDependencies: ['base'] }, exports: { './*': './*.ts' }, [field]: './edited.js' }) });

    expect((await hashed()) !== first).toBe(changes);
});

it('keeps the check hash through an edit to the editor settings of the compiler plugin, and changes it with any other option', async ({ workspace }) => {
    layered(workspace);
    const edited = async (options: string) => workspace.write({ 'libs/preset/tsconfig.preset.json': `{ "compilerOptions": { "allowUnreachableCode": false${options} } }` }).hashed({ graph: await graphed(workspace), project: 'lib', target: 'check--typescript' });
    const first = await edited('');

    expect([(await edited(', "plugins": [{ "name": "service" }]')) === first, (await edited(', "strict": false')) === first]).toStrictEqual([true, false]);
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
    workspace.install(Workspace.typescript, import.meta.resolve('oxlint/package.json')).write({ ...LIB, ...PLUGINS, 'libs/lib/index.ts': 'export const value = 1;\n', ...files });
    const graph = await workspace.graph(plugin);

    const resolved = spawnSync(...workspace.spawned(join(workspace.root, 'node_modules/.bin/oxlint'), ['--print-config'], { encoding: 'utf-8' }));
    const { files: hashed, external } = await workspace.planned({ graph: { ...graph, externalNodes: { ...TYPESCRIPT, ...OXLINT } }, project: 'lib', target: 'check--oxlint' });

    expect({ status: resolved.status, unprinted: printed.filter((specifier) => !resolved.stdout.includes(`"${specifier}"`)) }).toStrictEqual({ status: 0, unprinted: [] });
    expect({ files: read.filter((file) => !hashed.includes(file)), packages: packages.filter((name) => !external.includes(name)) }).toStrictEqual({ files: [], packages: [] });
});

it('hashes no plugin package of an override whose files match nothing in the project', async ({ workspace }) => {
    workspace.install(Workspace.typescript, import.meta.resolve('oxlint/package.json')).write({ ...LIB, ...PLUGINS, '.oxlintrc.json': '{"jsPlugins":["eslint-plugin-y"],"overrides":[{"files":["**/other/**/*.ts"],"jsPlugins":["eslint-plugin-x"]}]}', 'libs/lib/index.ts': 'export const value = 1;\n' });
    const graph = await workspace.graph(plugin);
    const { external } = await workspace.planned({ graph: { ...graph, externalNodes: { ...TYPESCRIPT, ...OXLINT } }, project: 'lib', target: 'check--oxlint' });

    expect(external).toContain('npm:eslint-plugin-y');
    expect(external).not.toContain('npm:eslint-plugin-x');
});

it.for([
    { file: 'libs/stylelint-plugin/plugin.ts', place: 'a workspace package the stylelint config imports', changes: true },
    { file: 'libs/stylelint-plugin/README.md', place: 'that package no import reaches', changes: false },
    { file: 'libs/app/theme.config.ts', place: 'the theme config of the project', changes: true },
])('hashes check apart after an edit to $file, $place: $changes', async ({ file, changes }, { workspace }) => {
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

it('hashes a file jscpd scans beside those its ignore rule matches', async ({ workspace }) => {
    const file = 'bin/.md';
    const config = { minLines: 1, minTokens: 1, format: ['markdown', 'python'], ignore: ['**/*[!/].{md,markdown,mkd}'] };
    const graph = await workspace.write({ ...ROOT, '.jscpd.json': Formatter.formatJson(config), [file]: '#!/usr/bin/env python3\nprint(2)\n' }).graph(plugin, { jscpdConfig: '.jscpd.json' });
    const run = spawnSync(...workspace.spawned('jscpd', ['--fail-on-empty', '--reporters', 'silent', file], { encoding: 'utf-8' }));

    assert.strictEqual(run.status, 0, run.stderr);
    const { files } = await workspace.planned({ graph, target: 'check--jscpd', project: 'root' });

    expect(files).toContain(file);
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

            'libs/lib/index.ts': 'export {};',
            'libs/lib/README.md': '# lib',
            'site/page.css': 'a { color: black; }',
            'crates/core/Cargo.toml': '[package]\nname = "core"\n',
            'libs/lib/pyproject.toml': '[project]\nname = "lib"\n',
        })
        .graph(plugin, { knipConfig: '.config/knip.json' });

    const { files } = await workspace.planned({ graph, target: 'check--knip', project: 'root' });

    expect(files.toSorted()).toStrictEqual(['.config/knip.json', '.github/workflows/ci.yml', 'libs/lib/index.ts', 'libs/lib/package.json', 'package-lock.json', 'package.json']);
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
