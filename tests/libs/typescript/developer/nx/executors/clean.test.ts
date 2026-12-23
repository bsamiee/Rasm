import { chmodSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { clean } from '@rasm/nx/executors/clean/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend(
        'cleaned',
        ({ workspace }) =>
            async ({ targets = {}, files = {}, options = () => ({}) }: { readonly targets?: object | undefined; readonly files?: Readonly<Record<string, string>> | undefined; readonly options?: ((recorded: (file: string, ...words: readonly string[]) => readonly [string, ...string[]]) => object) | undefined }) => {
                workspace
                    .write({ '.gitignore': '*.out\n', 'record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], process.argv.slice(3).join(','));\n", 'lib/project.json': Formatter.formatJson({ name: 'lib', targets }), 'lib/index.ts': 'export const lib = 1;\n', ...files })
                    .committed();
                const graph = await workspace.graph({});
                const failure = await clean(
                    options((file, ...words) => [execPath, join(workspace.root, 'record.mjs'), file, ...words]),
                    workspace.context({ graph, project: 'lib', target: 'clean' }),
                )
                    .then(() => undefined)
                    .catch((error: unknown) => error);
                return { failure, kept: [...workspace.files('.git', '.cache', '.gitignore', 'record.mjs', 'lib/project.json', 'lib/index.ts')].toSorted() };
            },
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe('clean executor', () => {
    test.for([
        {
            case: 'every target and every configuration declares',
            targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] }, archive: { executor: 'nx:noop', outputs: ['{options.outputPath}'], options: { outputPath: '.artifacts/distribution/lib' }, configurations: { release: { outputPath: '.artifacts/release/lib' } } } },
            files: { 'lib/packed/lib.out': '', '.artifacts/distribution/lib/lib.out': '', '.artifacts/release/lib/lib.out': '', '.artifacts/other/other.out': '' },
            kept: ['.artifacts/other/other.out'],
        },
        { case: 'a declared output beside the file its negation excludes', targets: { sign: { executor: 'nx:noop', outputs: ['{projectRoot}/packed', '!{projectRoot}/packed/lib.sig.out'] } }, files: { 'lib/packed/lib.out': '', 'lib/packed/lib.sig.out': '' }, kept: ['lib/packed/lib.sig.out'] },
        { case: 'an extglob output among other files of its folder', targets: { emit: { executor: 'nx:noop', outputs: ['{projectRoot}/out/@(a|b).out'] } }, files: { 'lib/out/a.out': '', 'lib/out/b.out': '', 'lib/out/c.out': '' }, kept: ['lib/out/c.out'] },
        { case: 'a declared output holding a tracked file below another output', targets: { stage: { executor: 'nx:noop', outputs: ['{projectRoot}/staged'] } }, files: { 'lib/staged/built.out': '', 'lib/staged/nested/source.txt': 'tracked', 'lib/staged/nested/built.out': '' }, kept: ['lib/staged/nested/source.txt'] },
        { case: 'targets declaring no or empty outputs', targets: { build: { executor: 'nx:noop' }, test: { executor: 'nx:noop', outputs: [] } }, files: { 'dist/lib/kept.out': '', 'lib/dist/kept.out': '' }, kept: ['dist/lib/kept.out', 'lib/dist/kept.out'] },
        { case: 'a workspace pattern', options: () => ({ patterns: ['lib/**/__pycache__'] }), files: { 'lib/pkg/__pycache__/a.out': '', 'lib/pkg/deep/__pycache__/b.out': '', 'other/__pycache__/c.out': '', 'lib/kept/__pycache__/tracked.py': '' }, kept: ['lib/kept/__pycache__/tracked.py', 'other/__pycache__/c.out'] },
        { case: 'a workspace pattern and its negation', options: () => ({ patterns: ['lib/*.out', '!lib/keep.out'] }), files: { 'lib/a.out': '', 'lib/keep.out': '' }, kept: ['lib/keep.out'] },
        { case: 'cache patterns without the cache option', options: () => ({ cachePatterns: ['lib/*.out'] }), files: { 'lib/a.out': '' }, kept: ['lib/a.out'] },
        { case: 'cache patterns with the cache option', options: () => ({ cache: true, cachePatterns: ['lib/*.out'] }), files: { 'lib/a.out': '' }, kept: [] },
        { case: 'a dry run', targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } }, options: () => ({ dryRun: true, patterns: ['lib/*.out'] }), files: { 'lib/packed/lib.out': '', 'lib/a.out': '' }, kept: ['lib/a.out', 'lib/packed/lib.out'] },
    ])('keeps $kept after cleaning $case', async (row, { cleaned }) => {
        await expect(cleaned(row)).resolves.toStrictEqual({ failure: undefined, kept: row.kept });
    });

    test.for([
        { output: '{projectRoot}/packed/deep/lib.out', files: { 'lib/packed/deep/lib.out': '' }, present: ['lib'] },
        { output: '{projectRoot}/..cache/out', files: { 'lib/..cache/out/lib.out': '' }, present: ['lib'] },
        { output: '{projectRoot}/packed/lib.out', files: { 'lib/packed/lib.out': '', 'lib/packed/notes.txt': '' }, present: ['lib', 'lib/packed'] },
        { output: '{workspaceRoot}/.artifacts/lib/lib.out', files: { '.artifacts/lib/lib.out': '' }, present: ['lib', '.artifacts/lib'] },
    ])('leaves $present of the folders holding $output', async ({ output, files, present }, { workspace, cleaned }) => {
        await cleaned({ targets: { emit: { executor: 'nx:noop', outputs: [output] } }, files });

        expect(['lib', 'lib/packed', 'lib/packed/deep', 'lib/..cache', '.artifacts/lib'].filter((folder) => existsSync(join(workspace.root, folder)))).toStrictEqual(present);
    });

    test('runs its commands in their folders with the words of the run appended, then removes outputs', async ({ workspace, cleaned }) => {
        workspace.write({ 'other/kept.txt': '' });

        const { failure, kept } = await cleaned({
            targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } },
            files: { 'lib/packed/lib.out': '' },
            options: (recorded) => ({ commands: [recorded('first.out', 'swept'), { command: recorded('second.out', 'scoped'), cwd: 'other' }], cwd: 'lib', __unparsed__: ['--verbose'] }),
        });

        expect([failure, kept, readFileSync(join(workspace.root, 'lib/first.out'), 'utf-8'), readFileSync(join(workspace.root, 'other/second.out'), 'utf-8')]).toStrictEqual([undefined, ['lib/first.out', 'other/kept.txt', 'other/second.out'], 'swept,--verbose', 'scoped,--verbose']);
    });

    test('removes nothing and runs no later command where a command fails', async ({ cleaned }) => {
        const { failure, kept } = await cleaned({ targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } }, files: { 'lib/packed/lib.out': '' }, options: (recorded) => ({ commands: [[execPath, '--eval', 'process.exit(3)'], recorded('after.out')] }) });

        expect(failure).toSatisfy(matchError(/ exited 3$/v));
        expect(kept).toStrictEqual(['lib/packed/lib.out']);
    });

    test.for([
        { cache: false, kept: ['store/drivers/entry.out', 'store/other.out'] },
        { cache: true, kept: ['pruned.out', 'store/other.out'] },
    ])('runs cache commands and empties cache folders only where cache is $cache', async ({ cache, kept }, { workspace, cleaned }) => {
        vi.stubEnv('TOOL_STORE', join(workspace.root, 'store'));

        const cleanedFiles = await cleaned({ files: { 'store/drivers/entry.out': '', 'store/other.out': '' }, options: (recorded) => ({ cache, cacheCommands: [recorded('pruned.out')], cacheFolders: [{ variable: 'TOOL_STORE', directory: 'drivers' }] }) });

        expect(cleanedFiles).toStrictEqual({ failure: undefined, kept });
    });

    test('empties a folder while keeping the Nx data and the roots of other projects inside it', async ({ workspace, cleaned }) => {
        vi.stubEnv('TOOL_STORE', join(workspace.root, 'store'));
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', join(workspace.root, 'store/nx'));

        const cleanedFiles = await cleaned({ files: { 'store/tool/dump.out': '', 'store/nx/project-graph.out': '', 'store/other/project.json': '{ "name": "other" }', 'store/other/built.out': '' }, options: () => ({ folders: [{ variable: 'TOOL_STORE' }] }) });

        expect(cleanedFiles).toStrictEqual({ failure: undefined, kept: ['store/nx/project-graph.out', 'store/other/built.out', 'store/other/project.json'] });
    });

    test('removes every output it can and fails naming each it could not remove', async ({ workspace, cleaned }) => {
        const sealed = join(workspace.write({ 'lib/sealed/lib.out': '' }).root, 'lib/sealed');
        chmodSync(sealed, 0o500);

        const { failure, kept } = await cleaned({ targets: { seal: { executor: 'nx:noop', outputs: ['{projectRoot}/sealed/lib.out'] }, pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } }, files: { 'lib/packed/lib.out': '' } });
        chmodSync(sealed, 0o755);

        expect(failure).toSatisfy(matchError(/lib\/sealed\/lib\.out/v));
        expect(kept).toStrictEqual(['lib/sealed/lib.out']);
    });
});
