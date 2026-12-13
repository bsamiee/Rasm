import { existsSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { build } from '@rasm/nx-typescript/executors/build/executor';
import { check } from '@rasm/nx-typescript/executors/check/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIB = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '', 'libs/lib/package.json': '{"name":"lib"}', 'libs/lib/index.ts': 'export const value = 1;' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('running the tsc targets', () => {
    it.for([
        { case: 'outDir holds declarations and source maps', target: 'build', files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","declaration":true,"declarationMap":true,"sourceMap":true}}' }, emitted: 'libs/lib/dist/index.js' },
        { case: 'no outDir places output beside its source', target: 'build', files: { 'libs/lib/tsconfig.json': '{"files":["src/index.ts"],"compilerOptions":{"declaration":true}}', 'libs/lib/src/index.ts': 'export {};' }, emitted: 'libs/lib/src/index.js' },
        { case: 'composite program roots at src beside outDir', target: 'build', files: { 'libs/lib/tsconfig.json': '{"include":["src"],"compilerOptions":{"composite":true,"rootDir":"src","outDir":"dist"}}', 'libs/lib/src/index.ts': 'export {};' }, emitted: 'libs/lib/dist/index.js' },
        { case: 'declarationDir sits apart from outDir', target: 'build', files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","declaration":true,"declarationDir":"types"}}' }, emitted: 'libs/lib/types/index.d.ts' },
        {
            case: 'nodenext program imports json module implies',
            target: 'build',
            files: {
                'libs/lib/package.json': '{"name":"lib","type":"module"}',
                'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","module":"nodenext"}}',
                'libs/lib/index.ts': "import data from './data.json' with { type: 'json' };\nexport const value = data.value;",
                'libs/lib/data.json': '{"value":1}',
            },
            emitted: 'libs/lib/dist/data.json',
        },
        {
            case: 'solution tsconfig references program in subfolder holding no manifest',
            target: 'build',
            files: { 'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./src"}]}', 'libs/lib/src/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}', 'libs/lib/src/index.ts': 'export {};' },
            emitted: 'libs/lib/src/dist/index.js',
        },
        {
            case: 'solution tsconfig reaches composite program through another solution',
            target: 'build',
            files: {
                'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.solution.json"}]}',
                'libs/lib/tsconfig.solution.json': '{"files":[],"references":[{"path":"./tsconfig.lib.json"}]}',
                'libs/lib/tsconfig.lib.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}',
            },
            emitted: 'libs/lib/dist/index.js',
        },
        {
            case: 'program references another program it builds first',
            target: 'build',
            files: {
                'libs/lib/tsconfig.json': '{"files":["index.ts"],"references":[{"path":"./tsconfig.core.json"}],"compilerOptions":{"composite":true,"outDir":"dist"}}',
                'libs/lib/tsconfig.core.json': '{"files":["core.ts"],"compilerOptions":{"composite":true,"outDir":"dist/core"}}',
                'libs/lib/core.ts': 'export {};',
            },
            emitted: 'libs/lib/dist/core/core.js',
        },
        { case: 'noEmit program checks incrementally', target: 'check', files: { 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true,"incremental":true}}' }, emitted: 'libs/lib/tsconfig.tsbuildinfo' },
    ])('declares every file $target writes when $case', async ({ files, target, emitted }, { workspace }) => {
        workspace.install(Workspace.typescript).write({ ...LIB, ...files });
        const graph = await workspace.graph(plugin);
        const before = workspace.files('node_modules', 'tmp');

        const { success } = target === 'build' ? await workspace.execute(build, { graph, project: 'lib', target }) : await workspace.execute(check, { graph, project: 'lib', target });

        const written = workspace.files('node_modules', 'tmp').difference(before);
        const cached = workspace.cached({ graph, project: 'lib', target });

        expect(success).toBe(true);
        expect([...written]).toContain(emitted);
        expect([...written.difference(cached)]).toStrictEqual([]);
        expect([...cached.intersection(before)]).toStrictEqual([]);
    });

    it('removes from its outDir the outputs of a source deleted since the last build, keeping files tsc does not write', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({ ...LIB, 'libs/lib/tsconfig.json': '{"include":["*.ts"],"compilerOptions":{"composite":true,"outDir":"dist","sourceMap":true}}', 'libs/lib/retired.ts': 'export {};', 'libs/lib/dist/native.node': '' });
        const built = await workspace.execute(build, { graph: await workspace.graph(plugin), project: 'lib', target: 'build' });
        workspace.remove('libs/lib/retired.ts');

        const rebuilt = await workspace.execute(build, { graph: await workspace.graph(plugin), project: 'lib', target: 'build' });

        expect([built.success, rebuilt.success, readdirSync(join(workspace.root, 'libs/lib/dist')).toSorted()]).toStrictEqual([true, true, ['index.d.ts', 'index.js', 'index.js.map', 'native.node', 'tsconfig.tsbuildinfo']]);
    });

    it('checks a program its tsconfig sets noEmit for without writing a file or inferring a build', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({ ...LIB, 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"outDir":"dist","declaration":true,"noEmit":true}}' });
        const graph = await workspace.graph(plugin);

        expect(graph.nodes['lib']?.data.targets?.['build']).toBeUndefined();

        const before = workspace.files('node_modules', 'tmp');

        const { success } = await workspace.execute(check, { graph, project: 'lib', target: 'check' });

        expect(success).toBe(true);
        expect([...workspace.files('node_modules', 'tmp').difference(before)]).toStrictEqual([]);
    });

    it('checks the program a workspace root solution references beside it, and no program of another project', async ({ workspace }) => {
        workspace.install(Workspace.typescript, import.meta.resolve('@rasm/nx-typescript/package.json')).write({
            ...LIB,
            'tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.node.json"},{"path":"./libs/lib"}]}',
            'tsconfig.node.json': '{"files":["tool.ts"],"compilerOptions":{"composite":true,"noEmit":true}}',
            'tool.ts': 'export {};',
            'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"composite":true,"outDir":"dist"}}',
            'libs/lib/index.ts': "export const value: number = 'text';",
        });
        const graph = await workspace.graph(plugin);
        const before = workspace.files('node_modules', 'tmp');

        const { success } = await workspace.execute(check, { graph, project: 'root', target: 'check--typescript' });

        expect(success).toBe(true);
        expect([...workspace.files('node_modules', 'tmp').difference(before)]).toStrictEqual(['tsconfig.node.tsbuildinfo']);
    });

    it('runs a referenced tsconfig whose name holds shell syntax as that file', async ({ workspace }) => {
        workspace.install(Workspace.typescript).write({
            ...LIB,
            'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig $(touch pwned).json"}]}',
            'libs/lib/tsconfig $(touch pwned).json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
        });
        const graph = await workspace.graph(plugin);

        const { success } = await workspace.execute(check, { graph, project: 'lib', target: 'check' });

        expect(success).toBe(true);
        expect(existsSync(join(workspace.root, 'libs/lib/pwned'))).toBe(false);
    });
});

describe('running the batched check executor', () => {
    it.for([
        { options: {}, success: true },
        { options: { denyWarnings: true }, success: false },
    ])('fails on a warning the oxlint configuration raises only where its options deny warnings ($options)', async ({ options, success }, { workspace }) => {
        workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
            .write({ ...LIB, 'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}', 'libs/lib/index.ts': 'debugger;\nexport const value = 1;', '.oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'warn' }, options }) });
        const graph = await workspace.graph(plugin);

        await expect(workspace.execute(check, { graph, project: 'lib', target: 'check' })).resolves.toMatchObject({ success });
    });

    it('uses the nearest Oxlint warning policy even when an ancestor config has a longer path', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
            .write({
                'package.json': '{"name":"root","workspaces":["a"]}',
                'package-lock.json': '',
                'oxlint.config.mts': 'export default { options: { denyWarnings: false } };',
                'a/package.json': '{"name":"a"}',
                'a/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'a/index.ts': 'debugger;',
                'a/.oxlintrc.json': '{"options":{"denyWarnings":true},"rules":{"no-debugger":"warn"}}',
            })
            .graph(plugin);

        expect(graph.nodes['a']?.data.targets?.['check']?.options).toMatchObject({ oxlint: { denyWarnings: true } });
        await expect(workspace.execute(check, { graph, project: 'a', target: 'check' })).resolves.toMatchObject({ success: false });
    });

    it('runs Oxlint across multiple projects in one batch alongside noEmit tsc checks and forwards explicit oxlintConfig', async ({ workspace }) => {
        workspace.install(Workspace.typescript, import.meta.resolve('oxlint/package.json')).write({
            'package.json': '{"name":"root","workspaces":["libs/*"]}',
            'package-lock.json': '',
            '.config/oxlintrc.json': Formatter.formatJson({ rules: { 'no-debugger': 'error' }, options: { denyWarnings: true } }),
            'libs/clean/package.json': '{"name":"clean"}',
            'libs/clean/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
            'libs/clean/index.ts': 'export const ok: number = 1;\n',
            'libs/lint-bad/package.json': '{"name":"lint-bad"}',
            'libs/lint-bad/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
            'libs/lint-bad/index.ts': 'debugger;\nexport const value = 1;\n',
            'libs/type-bad/package.json': '{"name":"type-bad"}',
            'libs/type-bad/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
            'libs/type-bad/index.ts': "export const value: number = 'bad';\n",
        });
        const graph = await workspace.graph(plugin, { oxlintConfig: '.config/oxlintrc.json' });

        const results = await workspace.batch(check, { graph, projects: ['clean', 'lint-bad', 'type-bad'], target: 'check' });

        expect({ clean: results['clean:check']?.success, lintBad: results['lint-bad:check']?.success, typeBad: results['type-bad:check']?.success }).toStrictEqual({ clean: true, lintBad: false, typeBad: false });
        expect(results['type-bad:check']?.terminalOutput).toContain('TS2322');
    });
});
