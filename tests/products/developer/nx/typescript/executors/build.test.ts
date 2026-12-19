import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { build } from '@rasm/nx-typescript/executors/build/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIB = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '', 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/index.ts': 'export const value = 1;' };

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { program: 'outDir holds declarations and source maps', target: 'build--tsc', files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","declaration":true,"declarationMap":true,"sourceMap":true}}' }, emitted: 'libs/lib/dist/index.js' },
    { program: 'no outDir places output beside its source', target: 'build--tsc', files: { 'libs/lib/tsconfig.json': '{"files":["src/index.ts"],"compilerOptions":{"declaration":true}}', 'libs/lib/src/index.ts': 'export {};' }, emitted: 'libs/lib/src/index.js' },
    { program: 'composite program roots at src beside outDir', target: 'build--tsc', files: { 'libs/lib/tsconfig.json': '{"include":["src"],"compilerOptions":{"composite":true,"rootDir":"src","outDir":"dist"}}', 'libs/lib/src/index.ts': 'export {};' }, emitted: 'libs/lib/dist/index.js' },
    { program: 'declarationDir sits apart from outDir', target: 'build--tsc', files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","declaration":true,"declarationDir":"types"}}' }, emitted: 'libs/lib/types/index.d.ts' },
    {
        program: 'nodenext program imports json module implies',
        target: 'build--tsc',
        files: {
            'libs/lib/package.json': '{"name":"lib","type":"module"}',
            'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","module":"nodenext"}}',
            'libs/lib/index.ts': "import data from './data.json' with { type: 'json' };\nexport const value = data.value;",
            'libs/lib/data.json': '{"value":1}',
        },
        emitted: 'libs/lib/dist/data.json',
    },
    {
        program: 'solution tsconfig references program in subfolder holding no manifest',
        target: 'build--tsc',
        files: { 'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./src"}]}', 'libs/lib/src/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}', 'libs/lib/src/index.ts': 'export {};' },
        emitted: 'libs/lib/src/dist/index.js',
    },
    {
        program: 'solution tsconfig reaches composite program through another solution',
        target: 'build--tsc',
        files: { 'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.solution.json"}]}', 'libs/lib/tsconfig.solution.json': '{"files":[],"references":[{"path":"./tsconfig.lib.json"}]}', 'libs/lib/tsconfig.lib.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}' },
        emitted: 'libs/lib/dist/index.js',
    },
    {
        program: 'program references another program it builds first',
        target: 'build--tsc',
        files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"references":[{"path":"./tsconfig.core.json"}],"compilerOptions":{"composite":true,"outDir":"dist"}}', 'libs/lib/tsconfig.core.json': '{"files":["core.ts"],"compilerOptions":{"composite":true,"outDir":"dist/core"}}', 'libs/lib/core.ts': 'export {};' },
        emitted: 'libs/lib/dist/core/core.js',
    },
    { program: 'noEmit program checks incrementally', target: 'check--tsc', files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true,"incremental":true}}' }, emitted: '.cache/tsc/libs/lib/tsconfig.tsbuildinfo' },
])('declares every file $target writes when $program', async ({ files, target, emitted }, { workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LIB, ...files });
    const graph = await workspace.graph(plugin);
    const before = workspace.files('node_modules', 'tmp');

    const { success } = await workspace.execute(build, { graph, project: 'lib', target });

    const written = workspace.files('node_modules', 'tmp').difference(before);
    const cached = workspace.cached({ graph, project: 'lib', target });

    expect(success).toBe(true);
    expect([...written]).toContain(emitted);
    expect([...written.difference(cached)]).toStrictEqual([]);
    expect([...cached.intersection(before)]).toStrictEqual([]);
});

it('removes from its outDir the outputs of a source deleted since the last build, keeping files tsc does not write', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LIB, 'libs/lib/tsconfig.json': '{"include":["*.ts"],"compilerOptions":{"composite":true,"outDir":"dist","sourceMap":true}}', 'libs/lib/retired.ts': 'export const prior = 71;', 'libs/lib/dist/native.node': 'compiled separately' });
    const built = await workspace.execute(build, { graph: await workspace.graph(plugin), project: 'lib', target: 'build--tsc' });
    const directory = join(workspace.root, 'libs/lib/dist');
    const retired = readFileSync(join(directory, 'retired.d.ts'), 'utf-8');
    workspace.write({ 'libs/lib/retired.ts': null });

    const rebuilt = await workspace.execute(build, { graph: await workspace.graph(plugin), project: 'lib', target: 'build--tsc' });

    expect([built.success, rebuilt.success, retired, readdirSync(directory).toSorted(), readFileSync(join(directory, 'native.node'), 'utf-8')]).toStrictEqual([true, true, 'export declare const prior = 71;\n', ['index.d.ts', 'index.js', 'index.js.map', 'native.node', 'tsconfig.tsbuildinfo'], 'compiled separately']);
});

it('checks a program its tsconfig sets noEmit for without writing a file or inferring a build', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LIB, 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","declaration":true,"noEmit":true}}' });
    const graph = await workspace.graph(plugin);

    expect(graph.nodes['lib']?.data.targets?.['build']).toBeUndefined();

    const before = workspace.files('node_modules', 'tmp');

    const { success } = await workspace.execute(build, { graph, project: 'lib', target: 'check--tsc' });

    expect(success).toBe(true);
    expect([...workspace.files('node_modules', 'tmp').difference(before)]).toStrictEqual([]);
});

it('checks the program a workspace root solution references beside it, and no program of another project', async ({ workspace }) => {
    workspace
        .install(Workspace.typescript, import.meta.resolve('@rasm/nx-typescript/package.json'))
        .write({
            ...LIB,
            'tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.node.json"},{"path":"./libs/lib"}]}',
            'tsconfig.node.json': '{"files":["tool.ts"],"compilerOptions":{"composite":true,"noEmit":true}}',
            'tool.ts': 'export {};',
            'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}',
            'libs/lib/index.ts': "export const value: number = 'text';",
        });
    const graph = await workspace.graph(plugin);
    const before = workspace.files('node_modules', 'tmp');

    const { success } = await workspace.execute(build, { graph, project: 'root', target: 'check--tsc' });

    expect(success).toBe(true);
    expect([...workspace.files('node_modules', 'tmp').difference(before)]).toStrictEqual(['.cache/tsc/tsconfig.node.tsbuildinfo']);
});

it('runs a referenced tsconfig whose name holds shell syntax as that file', async ({ workspace }) => {
    workspace.install(Workspace.typescript).write({ ...LIB, 'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig $(touch pwned).json"}]}', 'libs/lib/tsconfig $(touch pwned).json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}' });
    const graph = await workspace.graph(plugin);

    const { success } = await workspace.execute(build, { graph, project: 'lib', target: 'check--tsc' });

    expect(success).toBe(true);
    expect(existsSync(join(workspace.root, 'libs/lib/pwned'))).toBe(false);
});

it('keeps the hand-written scripts and declarations beside the sources of a tsconfig that emits there', async ({ workspace }) => {
    const kept = { 'libs/lib/src/vendor.js': 'export const vendor = 1;\n', 'libs/lib/src/vendor.d.ts': 'export declare const vendor: number;\n' };
    workspace.install(Workspace.typescript).write({ ...LIB, ...kept, 'libs/lib/tsconfig.json': '{ "include": ["src/*.ts"], "exclude": ["src/*.d.ts"], "compilerOptions": { "declaration": true } }', 'libs/lib/src/index.ts': 'export const value = 1;\n' });
    const graph = await workspace.graph(plugin);

    await expect(workspace.execute(build, { graph, project: 'lib', target: 'build--tsc' })).resolves.toMatchObject({ success: true });
    await expect(workspace.execute(build, { graph, project: 'lib', target: 'build--tsc' })).resolves.toMatchObject({ success: true });
    expect([Record.map(kept, (_, file) => readFileSync(join(workspace.root, file), 'utf-8')), existsSync(join(workspace.root, 'libs/lib/src/index.js'))]).toStrictEqual([kept, true]);
});
