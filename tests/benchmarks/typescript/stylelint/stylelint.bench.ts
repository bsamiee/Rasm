import { once } from 'node:events';
import { join, relative } from 'node:path';
import { Worker } from 'node:worker_threads';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Array, Effect, FileSystem, Order, Schema, Struct } from 'effect';
import stylelint from 'stylelint';
import taraz from 'stylelint-taraz';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const FIXTURES = join(import.meta.dirname, 'fixtures');

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeImport = Schema.decodeUnknownSync(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), exported: Schema.Array(Schema.String) })]));

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('stylelint-taraz', () => {
    it('first import in a new worker', async ({ bench, signal }) => {
        await Workload.measure(bench, [[1, 'stylelint-taraz']], (workload) => [
            workload('import stylelint-taraz', {
                work: async (specifier) => {
                    await using worker = new Worker(new URL('cold-import.worker.ts', import.meta.url), { workerData: specifier, execArgv: [] });
                    const [loaded] = decodeImport(await once(worker, 'message', { signal }));
                    return loaded;
                },
                verify: ({ exported }) => assert.deepStrictEqual(exported, ['default']),
                digest: Struct.get('exported'),
            }),
        ]);
    });

    it('preset over the pinned sheets of a package', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const packages = yield* Effect.forEach(['mezrab', 'ui'], (folder) =>
                fs.glob('**/*.css', { root: join(FIXTURES, folder) }).pipe(
                    Effect.map((found) => Array.sort(found, Order.String).map((file) => join(FIXTURES, folder, file))),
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
                            digest: (results) => results.map(({ source = '', warnings }) => [relative(import.meta.dirname, source), warnings.map(({ rule, line, column, text }) => [rule, line, column, text])]),
                        }),
                    ],
                ),
            );
        }).pipe(Effect.provide(layer), Effect.runPromise));
});
