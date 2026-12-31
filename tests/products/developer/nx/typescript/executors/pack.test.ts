import { execFileSync } from 'node:child_process';
import { mkdirSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { readJsonFile } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { buildExecutor } from '@rasm/nx-typescript/executors/build/executor';
import { packExecutor } from '@rasm/nx-typescript/executors/pack/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const MANIFEST = { name: 'lib', version: '1.0.0', type: 'module', files: ['dist', 'unit.d.ts'] };

const PUBLISHED = {
    'package.json': '{ "name": "root", "type": "module", "workspaces": ["libs/*"], "license": "MIT", "repository": { "type": "git", "url": "https://example.com/root.git" } }',
    'package-lock.json': '{ "name": "root", "lockfileVersion": 3, "packages": {} }',
    'tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.server.json" }] }',
    'tsconfig.server.json': '{ "compilerOptions": { "composite": true, "module": "nodenext" }, "include": ["libs"], "exclude": ["**/dist"] }',
    'libs/lib/package.json': Formatter.formatJson({ ...MANIFEST, bin: { lib: './cli.ts' }, exports: { './shapes/*': { default: './shapes/*.ts' }, './unit': './unit.d.ts', './package.json': './package.json' }, imports: { '#/*': './*.ts' }, sideEffects: ['./cli.ts', './cli.tsx'] }),
    'libs/lib/cli.ts': "import { circle } from '#/shapes/circle';\n\ndeclare const console: { readonly log: (value: number) => void };\n\nconsole.log(circle(1));\n",
    'libs/lib/scale.ts': 'export const scale = (value: number): number => value * 2;\n',
    'libs/lib/shapes/circle.ts': "import { scale } from '#/scale';\n\nexport const circle = (radius: number): number => scale(radius) * 3;\n",
    'libs/lib/unit.d.ts': "export type Unit = 'cm' | 'mm';\n",
    'consumer/package.json': '{ "name": "consumer", "type": "module" }',
    'consumer/tsconfig.json': '{ "compilerOptions": { "module": "nodenext", "strict": true, "noEmit": true }, "files": ["index.ts"] }',
    'consumer/index.ts': "import { circle } from 'lib/shapes/circle';\nimport type { Unit } from 'lib/unit';\n\nexport const unit: Unit = 'cm';\nexport const area: number = circle(2);\n",
    'consumer/index.js': "import { circle } from 'lib/shapes/circle';\n\nconsole.log(circle(2));\n",
};

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { manager: 'pnpm', archive: 'lib.tgz', files: { 'package.json': '{"name":"root"}', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n' }, neighbors: [] },
    { manager: 'npm', archive: 'lib.tgz', files: { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '{"name":"root","lockfileVersion":3,"packages":{}}', '.artifacts/npm/lib/prior.tgz': 'obsolete', '.artifacts/npm/lib/keep.txt': 'unrelated' }, neighbors: ['keep.txt', 'prior.tgz'] },
])('packs with $manager one cacheable tarball of the manifest files and leaves its neighbors', async ({ manager, archive, files, neighbors }, { workspace }) => {
    const source = 'export const answer = 37;\n';
    const folder = `.artifacts/${manager}/lib`;
    const graph = await workspace.write({ ...files, 'libs/lib/package.json': '{"name":"lib","version":"1.0.0","files":["index.js"]}', 'libs/lib/index.js': source, 'libs/lib/notes.txt': 'unlisted' }).graph(plugin, { outputPath: `.artifacts/${manager}/{projectName}` });
    const task = { graph, project: 'lib', target: 'pack' };
    const tar = (mode: string, ...entries: readonly string[]) => execFileSync(...workspace.spawned('tar', [mode, join(workspace.root, folder, archive), ...entries], { encoding: 'utf-8' }));

    await expect(workspace.execute(packExecutor, task)).resolves.toMatchObject({ success: true });

    expect([readdirSync(join(workspace.root, folder)).toSorted(), tar('-tzf').trimEnd().split('\n').toSorted(), tar('-xOzf', 'package/index.js'), [...workspace.cached(task)]]).toStrictEqual([[...neighbors, archive].toSorted(), ['package/index.js', 'package/package.json'], source, [`${folder}/${archive}`]]);
});

it('publishes a package Node imports and the compiler checks from its tarball alone, naming its compiled modules', async ({ workspace }) => {
    const graph = await workspace.install(Workspace.typescript).write(PUBLISHED).graph(plugin, { outputPath: '.artifacts/{projectName}' });
    await workspace.batch(buildExecutor, { graph, projects: ['lib'], target: 'build' });
    await workspace.execute(packExecutor, { graph, project: 'lib', target: 'pack' });
    const installed = join(workspace.root, 'consumer/node_modules/lib');
    const run = (program: string, ...args: readonly string[]) => execFileSync(...workspace.spawned(program, args, { encoding: 'utf-8' }));
    mkdirSync(installed, { recursive: true });
    run('tar', '-xzf', '.artifacts/lib/lib.tgz', '--strip-components=1', '-C', installed);

    const checked = run('node_modules/.bin/tsc', '-p', 'consumer');
    const printed = ['consumer/index.js', join(installed, 'dist/cli.js')].map((module) => run(execPath, module));

    expect({ checked, printed }).toStrictEqual({ checked: '', printed: ['12\n', '6\n'] });
    expect(readJsonFile(join(installed, 'package.json'))).toStrictEqual({
        ...MANIFEST,
        license: 'MIT',
        repository: { type: 'git', url: 'https://example.com/root.git', directory: 'libs/lib' },
        bin: { lib: './dist/cli.js' },
        exports: { './shapes/*': { default: './dist/shapes/*.js' }, './unit': './unit.d.ts', './package.json': './package.json' },
        imports: { '#/*': './dist/*.js' },
        sideEffects: ['./dist/cli.js'],
    });
});
