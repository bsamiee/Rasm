import { chmodSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { cleanExecutor } from '@rasm/nx/executors/clean/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Order } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('printed', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend(
        'runClean',
        ({ workspace, printed }) =>
            async ({ targets = {}, files = {}, options = () => ({}) }: { readonly targets?: object | undefined; readonly files?: Readonly<Record<string, string>> | undefined; readonly options?: ((recorded: (file: string, ...words: readonly string[]) => readonly [string, ...string[]]) => object) | undefined }) => {
                workspace
                    .write({ '.gitignore': '*.out\n', 'record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], process.argv.slice(3).join(','));\n", 'lib/project.json': Formatter.formatJson({ name: 'lib', targets }), 'lib/index.ts': 'export const lib = 1;\n', ...files })
                    .committed();
                const graph = await workspace.graph({});

                const failure = await cleanExecutor(
                    options((file, ...words) => [execPath, join(workspace.root, 'record.mjs'), file, ...words]),
                    workspace.context({ graph, project: 'lib', target: 'clean' }),
                )
                    .then(() => undefined)
                    .catch((error: unknown) => error);

                return { failure, remaining: [...workspace.files('.git', '.cache', '.gitignore', 'record.mjs', 'lib/project.json', 'lib/index.ts')].toSorted(), printed: printed.mock.calls.flat().toSorted(Order.String) };
            },
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe('clean executor', () => {
    test.for([
        {
            case: 'every target and every configuration declares',
            targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] }, archive: { executor: 'nx:noop', outputs: ['{options.outputPath}'], options: { outputPath: '.artifacts/distribution/lib' }, configurations: { release: { outputPath: '.artifacts/release/lib' } } } },
            files: { 'lib/packed/lib.out': '', '.artifacts/distribution/lib/lib.out': '', '.artifacts/release/lib/lib.out': '', '.artifacts/other/other.out': '' },
            remaining: ['.artifacts/other/other.out'],
            printed: ['removed: .artifacts/distribution/lib', 'removed: .artifacts/release/lib', 'removed: lib/packed'],
        },
        {
            case: 'a declared output beside the file its negation excludes',
            targets: { sign: { executor: 'nx:noop', outputs: ['{projectRoot}/packed', '!{projectRoot}/packed/lib.sig.out'] } },
            files: { 'lib/packed/lib.out': '', 'lib/packed/lib.sig.out': '' },
            remaining: ['lib/packed/lib.sig.out'],
            printed: ['removed: lib/packed/lib.out'],
        },
        {
            case: 'an extglob output among other files of its folder',
            targets: { emit: { executor: 'nx:noop', outputs: ['{projectRoot}/out/@(a|b).out'] } },
            files: { 'lib/out/a.out': '', 'lib/out/b.out': '', 'lib/out/c.out': '' },
            remaining: ['lib/out/c.out'],
            printed: ['removed: lib/out/a.out', 'removed: lib/out/b.out'],
        },
        {
            case: 'a declared output holding a tracked file below another output',
            targets: { stage: { executor: 'nx:noop', outputs: ['{projectRoot}/staged'] } },
            files: { 'lib/staged/built.out': '', 'lib/staged/nested/source.txt': 'tracked', 'lib/staged/nested/built.out': '' },
            remaining: ['lib/staged/nested/source.txt'],
            printed: ['kept: lib/staged/nested/source.txt, tracked', 'removed: lib/staged/built.out', 'removed: lib/staged/nested/built.out'],
        },
        { case: 'targets declaring no or empty outputs', targets: { build: { executor: 'nx:noop' }, test: { executor: 'nx:noop', outputs: [] } }, files: { 'dist/lib/kept.out': '', 'lib/dist/kept.out': '' }, remaining: ['dist/lib/kept.out', 'lib/dist/kept.out'], printed: [] },
        {
            case: 'a workspace pattern',
            options: () => ({ patterns: ['lib/**/__pycache__'] }),
            files: { 'lib/pkg/__pycache__/a.out': '', 'lib/pkg/deep/__pycache__/b.out': '', 'other/__pycache__/c.out': '', 'lib/kept/__pycache__/tracked.py': '' },
            remaining: ['lib/kept/__pycache__/tracked.py', 'other/__pycache__/c.out'],
            printed: ['kept: lib/kept/__pycache__/tracked.py, tracked', 'removed: lib/pkg, empty', 'removed: lib/pkg/__pycache__', 'removed: lib/pkg/deep, empty', 'removed: lib/pkg/deep/__pycache__'],
        },
        { case: 'a workspace pattern and its negation', options: () => ({ patterns: ['lib/*.out', '!lib/keep.out'] }), files: { 'lib/a.out': '', 'lib/keep.out': '' }, remaining: ['lib/keep.out'], printed: ['removed: lib/a.out'] },
        { case: 'cache patterns without the cache option', options: () => ({ cachePatterns: ['lib/*.out'] }), files: { 'lib/a.out': '' }, remaining: ['lib/a.out'], printed: [] },
        { case: 'cache patterns with the cache option', options: () => ({ cache: true, cachePatterns: ['lib/*.out'] }), files: { 'lib/a.out': '' }, remaining: [], printed: ['removed: lib/a.out'] },
        {
            case: 'a dry run',
            targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } },
            options: () => ({ dryRun: true, patterns: ['lib/*.out'] }),
            files: { 'lib/packed/lib.out': '', 'lib/a.out': '' },
            remaining: ['lib/a.out', 'lib/packed/lib.out'],
            printed: ['would remove: lib/a.out', 'would remove: lib/packed'],
        },
    ])('keeps $remaining after cleaning $case, naming what it did', async ({ remaining, printed, ...row }, { runClean }) => {
        await expect(runClean(row)).resolves.toStrictEqual({ failure: undefined, remaining, printed });
    });

    test.for([
        { output: '{projectRoot}/packed/deep/lib.out', files: { 'lib/packed/deep/lib.out': '' }, present: ['lib'] },
        { output: '{projectRoot}/..cache/out', files: { 'lib/..cache/out/lib.out': '' }, present: ['lib'] },
        { output: '{projectRoot}/packed/lib.out', files: { 'lib/packed/lib.out': '', 'lib/packed/notes.txt': '' }, present: ['lib', 'lib/packed'] },
        { output: '{workspaceRoot}/.artifacts/lib/lib.out', files: { '.artifacts/lib/lib.out': '' }, present: ['lib', '.artifacts/lib'] },
    ])('leaves $present of the folders holding $output', async ({ output, files, present }, { workspace, runClean }) => {
        await runClean({ targets: { emit: { executor: 'nx:noop', outputs: [output] } }, files });

        expect(['lib', 'lib/packed', 'lib/packed/deep', 'lib/..cache', '.artifacts/lib'].filter((folder) => existsSync(join(workspace.root, folder)))).toStrictEqual(present);
    });

    test('runs its commands in their folders with the words of the run appended, then removes outputs', async ({ workspace, runClean }) => {
        workspace.write({ 'other/kept.txt': '' });

        const { failure, remaining } = await runClean({
            targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } },
            files: { 'lib/packed/lib.out': '' },
            options: (recorded) => ({
                commands: [
                    { command: recorded('first.out', 'swept'), cwd: 'lib' },
                    { command: recorded('second.out', 'scoped'), cwd: 'other' },
                ],
                __unparsed__: ['--verbose'],
            }),
        });

        expect([failure, remaining, readFileSync(join(workspace.root, 'lib/first.out'), 'utf-8'), readFileSync(join(workspace.root, 'other/second.out'), 'utf-8')]).toStrictEqual([undefined, ['lib/first.out', 'other/kept.txt', 'other/second.out'], 'swept,--verbose', 'scoped,--verbose']);
    });

    test('removes nothing and runs no later command where a command fails', async ({ runClean }) => {
        const { failure, remaining } = await runClean({ targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } }, files: { 'lib/packed/lib.out': '' }, options: (recorded) => ({ commands: [[execPath, '--eval', 'process.exit(3)'], recorded('after.out')] }) });

        expect(failure).toSatisfy(matchError(/ exited 3$/v));
        expect(remaining).toStrictEqual(['lib/packed/lib.out']);
    });

    test.for([
        { cache: false, remaining: [] },
        { cache: true, remaining: ['pruned.out'] },
    ])('runs cache commands only where cache is $cache', async ({ cache, remaining }, { runClean }) => {
        await expect(runClean({ options: (recorded) => ({ cache, cacheCommands: [recorded('pruned.out')] }) })).resolves.toStrictEqual({ failure: undefined, remaining, printed: [] });
    });

    test('removes every output it can and fails naming each it could not remove', async ({ workspace, runClean }) => {
        const sealed = join(workspace.write({ 'lib/sealed/lib.out': '' }).root, 'lib/sealed');
        chmodSync(sealed, 0o500);

        const { failure, remaining } = await runClean({ targets: { seal: { executor: 'nx:noop', outputs: ['{projectRoot}/sealed/lib.out'] }, pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed'] } }, files: { 'lib/packed/lib.out': '' } });
        chmodSync(sealed, 0o755);

        expect(failure).toSatisfy(matchError(/lib\/sealed\/lib\.out/v));
        expect(remaining).toStrictEqual(['lib/sealed/lib.out']);
    });
});
