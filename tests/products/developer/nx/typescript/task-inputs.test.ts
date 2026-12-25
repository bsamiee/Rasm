import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import plugin from '@rasm/nx-typescript';
import { buildExecutor } from '@rasm/nx-typescript/executors/build/executor';
import { runExecutor } from '@rasm/nx/executors/run/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { assert, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const LIB = {
    'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.node.json" }] }',
    'tsconfig.node.json': '{ "include": ["libs"], "compilerOptions": { "composite": true, "module": "preserve" } }',
    'package.json': '{"name":"root","workspaces":["libs/*"]}',
    'package-lock.json': '',
    'libs/lib/package.json': '{"name":"lib"}',
};
const UP = { name: 'up', exports: { './*': './*.ts' }, dependencies: { base: 'workspace:*' }, nx: { implicitDependencies: ['base'] } };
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
    'libs/up/package.json': Formatter.formatJson(UP),
    'libs/up/index.ts': "import { width } from 'base/index';\n\nexport const up = (value: number): number => value + width;\n",
    'libs/lib/package.json': '{ "name": "lib", "dependencies": { "up": "workspace:*" }, "nx": { "implicitDependencies": ["up"] } }',
    'libs/lib/client.d.ts': 'declare const local: string;\n',
    'libs/lib/index.ts': "import { up } from 'up/index';\n\nexport const lib: number = up(1);\n",
    'libs/apart/package.json': '{ "name": "apart" }',
    'libs/apart/index.ts': 'export const apart = 1;\n',
};
const listing = (...exclude: readonly string[]) => Formatter.formatJson({ extends: ['./tsconfig.base.json', 'preset/tsconfig.preset.json'], include: ['libs'], exclude });
const RULES = ['x', 'y', 'z'].map((name) => `eslint-plugin-${name}`);
const PLUGINS = Record.fromEntries(
    RULES.flatMap((name) => [
        [`node_modules/${name}/package.json`, Formatter.formatJson({ name, version: '1.0.0', type: 'module', exports: './index.js' })],
        [`node_modules/${name}/index.js`, `export default { meta: { name: '${name}' }, rules: {} };\n`],
    ]),
);
const ROOT = { 'package.json': '{ "name": "root", "type": "module", "workspaces": ["libs/*"] }', 'package-lock.json': '' };

const layered = (workspace: Workspace) =>
    workspace
        .install(Workspace.typescript)
        .write(LAYERED)
        .install(...['preset', 'base', 'up'].map((name) => pathToFileURL(join(workspace.root, 'libs', name, 'package.json')).href));

const MANIFEST_FIELDS = ['name', 'type', 'exports', 'imports', 'main', 'module', 'types', 'typings', 'typesVersions'];

const it = Workspace.it.extend('checked', { scope: 'file' }, async ({ fileWorkspace }) => {
    layered(fileWorkspace).write({ 'nx.json': Formatter.formatJson({ namedInputs: { manifest: [{ json: '{projectRoot}/package.json', fields: MANIFEST_FIELDS }] } }) });
    const hashed = async () => {
        const graph = await fileWorkspace.graph(plugin);
        await fileWorkspace.batch(buildExecutor, { graph, projects: ['base'], target: 'check--typescript' });
        return fileWorkspace.hashed({ graph, project: 'lib', target: 'check--typescript' });
    };
    return { workspace: fileWorkspace, hashed, before: await hashed() };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('hashes the sources and configs a project compiles under, the declarations its dependencies write at any depth, and no source of another project', async ({ workspace }) => {
    layered(workspace);
    const graph = await workspace.graph(plugin);
    await workspace.batch(buildExecutor, { graph, projects: ['base', 'up'], target: 'check--typescript' });

    const { files, depOutputs } = await workspace.planned({ graph, project: 'lib', target: 'check--typescript' });

    expect(['libs/lib/index.ts', 'libs/lib/client.d.ts', 'libs/base/client.d.ts', 'libs/up/package.json', 'tsconfig.json', 'tsconfig.node.json', 'tsconfig.base.json', 'libs/preset/tsconfig.preset.json'].filter((file) => !files.includes(file))).toStrictEqual([]);
    expect(files.filter((file) => /^libs\/(?:apart|base|up)\/.*(?<!\.d)\.(?:md|ts)$/v.test(file))).toStrictEqual([]);
    expect(depOutputs.toSorted()).toStrictEqual(['.cache/tsc/base/dist/index.d.ts', '.cache/tsc/up/dist/index.d.ts']);
});

it.for<{ readonly edit: string; readonly file: keyof typeof LAYERED; readonly text: string; readonly changes: boolean }>([
    { edit: 'a body two packages up', file: 'libs/base/index.ts', text: "import size from './size.json';\n\nexport const width: number = size.width * 2;\n", changes: false },
    { edit: 'an exported type two packages up', file: 'libs/base/index.ts', text: "import size from './size.json';\n\nexport const width: number | undefined = size.width;\n", changes: true },
    { edit: 'the editor settings of the compiler plugin', file: 'libs/preset/tsconfig.preset.json', text: '{ "compilerOptions": { "allowUnreachableCode": false, "plugins": [{ "name": "service" }] } }', changes: false },
    { edit: 'the files a config lists of a project apart', file: 'tsconfig.node.json', text: listing('libs/apart/index.ts'), changes: false },
    { edit: 'the files a config lists of the project', file: 'tsconfig.node.json', text: listing('libs/lib/client.d.ts'), changes: true },
    { edit: 'the files a config lists of a project two packages up', file: 'tsconfig.node.json', text: listing('libs/base/client.d.ts'), changes: true },
    { edit: 'the files a config lists by their names in every project', file: 'tsconfig.node.json', text: listing('**/client.d.ts'), changes: true },
    { edit: 'a compiler option', file: 'libs/preset/tsconfig.preset.json', text: '{ "compilerOptions": { "allowUnreachableCode": false, "strict": false } }', changes: true },
    { edit: 'the description of an upstream manifest, which the manifest named input leaves out', file: 'libs/up/package.json', text: Formatter.formatJson({ ...UP, description: './edited.js' }), changes: false },
    { edit: 'the exports of an upstream manifest', file: 'libs/up/package.json', text: Formatter.formatJson({ ...UP, exports: './edited.js' }), changes: true },
])('hashes check of a dependent apart after an edit to $edit: $changes', async ({ file, text, changes }, { checked: { workspace, hashed, before } }) => {
    workspace.write({ [file]: text });
    const after = await hashed();
    workspace.write({ [file]: LAYERED[file] });

    expect(after !== before).toBe(changes);
});

it('hashes check of a dependent apart after an edit to the description of an upstream manifest where nx.json declares no manifest named input', async ({ workspace }) => {
    layered(workspace);
    const hashed = async () => workspace.hashed({ graph: await workspace.graph(plugin), project: 'lib', target: 'check--typescript' });
    const before = await hashed();

    workspace.write({ 'libs/up/package.json': Formatter.formatJson({ ...UP, description: './edited.js' }) });

    await expect(hashed()).resolves.not.toBe(before);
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
    const { files: hashed, external } = await workspace.planned({ graph, project: 'lib', target: 'check--oxlint' });

    expect({ status: resolved.status, unprinted: printed.filter((specifier) => !resolved.stdout.includes(`"${specifier}"`)) }).toStrictEqual({ status: 0, unprinted: [] });
    expect({ files: read.filter((file) => !hashed.includes(file)), packages: packages.filter((name) => !external.includes(name)) }).toStrictEqual({ files: [], packages: [] });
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

it.for([
    { config: '.config/knip.json', text: '{"ignoreBinaries":["uv"]}', stylesheets: [] },
    { config: '.config/knip.config.ts', text: "export default { ignoreBinaries: ['uv'] };\n", stylesheets: ['site/page.css'] },
])('hashes the files Knip reads under $config, its stylesheets ($stylesheets) where a compiler of the config can read them, and no file of a framework Knip never loads', async ({ config, text, stylesheets }, { workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, new URL('../package.json', import.meta.resolve('knip')).href)
        .write({
            ...ROOT,
            [config]: text,
            '.github/workflows/ci.yml': 'on: push\n',
            'libs/lib/package.json': '{"name":"lib"}',

            'libs/lib/index.ts': 'export {};',
            'libs/lib/README.md': '# lib',
            'site/page.css': 'a { color: black; }',
            'crates/core/Cargo.toml': '[package]\nname = "core"\n',
            'libs/lib/pyproject.toml': '[project]\nname = "lib"\n',
        })
        .graph(plugin, { knipConfig: config });

    const { files } = await workspace.planned({ graph, target: 'check--knip', project: 'root' });

    expect(files.toSorted()).toStrictEqual([config, '.github/workflows/ci.yml', 'libs/lib/index.ts', 'libs/lib/package.json', 'package-lock.json', 'package.json', ...stylesheets]);
});

it('lets Knip load a configuration through a CommonJS package that holds the source of a module as text', async ({ workspace }) => {
    const graph = await workspace
        .install(Workspace.typescript, ...['knip', 'vitest'].map((name) => new URL('../package.json', import.meta.resolve(name)).href))
        .write({
            ...ROOT,
            'package.json': '{ "name": "root", "type": "module", "scripts": { "test": "vitest run" }, "devDependencies": { "runtime": "1.0.0", "vitest": "1.0.0" } }',
            'node_modules/runtime/package.json': '{ "name": "runtime", "version": "1.0.0" }',
            'node_modules/runtime/index.js': "const from = (loaded) => Object.assign(Object.create(Object.getPrototypeOf(loaded)), loaded.__esModule ? {} : { default: loaded });\nexports.folder = from(require('node:path')).default.join('a', 'b');\nexports.worker = `\nexport default {};\n`;\n",
            'vitest.config.ts': "import { folder } from 'runtime';\n\nexport default { test: { dir: folder } };\n",
        })
        .graph(plugin, {});

    await expect(workspace.execute(runExecutor, { graph, project: 'root', target: 'check--knip' })).resolves.toMatchObject({ success: true });
});
