import { dirname, join, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { coldImport } from '@rasm/bench/cold-import';
import { extractCorpus } from '@rasm/bench/extract-corpus';
import { Workload } from '@rasm/bench/workload';
import { Array, Effect, FileSystem, Order, Struct } from 'effect';
import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('stylelint-taraz', () => {
    it('first import in a new worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, import.meta.resolve('stylelint-taraz')]], (workload) => [workload('import stylelint-taraz', { work: coldImport, verify: ({ exported }) => assert.deepStrictEqual(exported, ['default']), digest: Struct.get('exported') })]);
    });

    it('preset over the pinned sheets of a package', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const corpus = yield* extractCorpus(join(import.meta.dirname, 'fixtures'), 'ce8d5df2af667ebd9e2bd2c4cc617b7611ceb045');
            const packages = yield* Effect.forEach(['mezrab', 'ui'], (folder) =>
                fs.glob('**/*.css', { root: join(corpus, folder) }).pipe(
                    Effect.map((found) => Array.sort(found, Order.String).map((file) => join(corpus, folder, file))),
                    Effect.flatMap((files) => Effect.forEach(files, (file) => Effect.map(fs.readFileString(file), (code) => ({ file, code, references: files })))),
                ),
            );
            yield* Effect.promise(() =>
                Workload.measure(
                    bench,
                    packages.map((sheets) => [sheets.length, sheets] as const),
                    (workload) => [
                        workload('stylelint.lint preset with package references sheets', {
                            work: async (input) => {
                                const reports = await Promise.all(input.map(({ file, code, references }) => stylelint.lint({ code, codeFilename: file, config: { ...taraz, referenceFiles: [{ files: references }] } })));
                                return reports.flatMap(Struct.get('results'));
                            },
                            verify: (results, input) =>
                                assert.deepStrictEqual(
                                    results.map(({ source, ignored = false, invalidOptionWarnings, parseErrors }) => ({ source, ignored, invalidOptionWarnings, parseErrors })),
                                    input.map(({ file }) => ({ source: file, ignored: false, invalidOptionWarnings: [], parseErrors: [] })),
                                ),
                            digest: (results) => results.map(({ source = '', warnings }) => [relative(dirname(corpus), source), warnings.map(({ rule, line, column, text }) => [rule, line, column, text])]),
                        }),
                    ],
                ),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
