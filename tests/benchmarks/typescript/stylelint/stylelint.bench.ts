import { once } from 'node:events';
import { join, relative, sep } from 'node:path';
import { Worker } from 'node:worker_threads';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Array, Effect, FileSystem, identity, Order, PathFilter, Schema, Struct } from 'effect';
import stylelint, { type Config } from 'stylelint';
import taraz from 'stylelint-taraz';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = join(import.meta.dirname, 'fixtures');

const HEADER = [
    '@layer tokens, components;',
    '@custom-media --wide (width >= 48rem);',
    '@property --progress { syntax: "<number>"; inherits: false; initial-value: 0; }',
    '@function --step(--n <number>) returns <length> { result: calc(var(--n) * 4px); }',
    '@layer tokens { :root { --ink: oklch(24% 0.02 260deg); --surface: oklch(98% 0.01 260deg); } }',
    '@layer components {',
];

// --- [MODELS] --------------------------------------------------------------------------

const decodeImport = Schema.decodeUnknownSync(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), exported: Schema.Array(Schema.String) })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = async (sheets: readonly { readonly file: string; readonly code: string; readonly references: readonly string[] }[], configure: (references: readonly string[]) => Config) => {
    const reports = await Promise.all(sheets.map(({ file, code, references }) => stylelint.lint({ code, codeFilename: file, config: configure(references) })));
    return reports.flatMap(Struct.get('results'));
};

const verifyLint = (results: Awaited<ReturnType<typeof lint>>, sheets: Parameters<typeof lint>[0]) =>
    assert.deepStrictEqual(
        results.map(({ source, ignored = false, invalidOptionWarnings, parseErrors }) => ({ source, ignored, invalidOptionWarnings, parseErrors })),
        sheets.map(({ file }) => ({ source: file, ignored: false, invalidOptionWarnings: [], parseErrors: [] })),
    );

const warningsOf = (results: Awaited<ReturnType<typeof lint>>) => results.map(({ source = '', warnings }) => [relative(import.meta.dirname, source), warnings.map(({ rule, line, column, text }) => [rule, line, column, text])]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz', () => {
    it.for([
        { entry: 'stylelint-taraz', members: ['default'] },
        { entry: 'stylelint-taraz/theme-loader', members: ['themeReference'] },
    ])('first import of $entry in a new worker', async ({ entry, members }, { bench, signal }) => {
        await Workload.measure(bench, [[1, entry]], (workload) => [
            workload(`import ${entry}`, {
                work: async (specifier) => {
                    await using worker = new Worker(new URL('cold-import.worker.ts', import.meta.url), { workerData: specifier, execArgv: [] });
                    const [loaded] = decodeImport(await once(worker, 'message', { signal }));
                    return loaded;
                },
                verify: ({ exported }) => assert.deepStrictEqual(exported, members),
                digest: Struct.get('exported'),
            }),
        ]);
    });

    it('preset over a generated sheet', async ({ bench }) => {
        await Workload.measure(
            bench,
            [50, 500].map((count) => {
                const rules = Array.makeBy(count, (index) => `  .card-${index} { color: var(--ink); background: var(--surface); display: grid; grid-template-columns: minmax(0, 1fr); padding: --step(2); }`);
                return [count, { sheets: [{ file: join(import.meta.dirname, 'generated.css'), code: [...HEADER, ...rules, '}'].join('\n'), references: [] }], repeated: Array.range(HEADER.length + 2, HEADER.length + count) }] as const;
            }),
            (workload) => [
                workload('stylelint.lint preset rules', {
                    work: ({ sheets }) => lint(sheets, () => taraz),
                    verify: (results, { sheets, repeated }) => {
                        verifyLint(results, sheets);
                        assert.deepStrictEqual(
                            Array.sort(
                                results.flatMap(({ warnings }) => warnings.flatMap(({ rule, line }) => (rule === 'taraz/no-duplicate-rule-bodies' ? [line] : []))),
                                Order.Number,
                            ),
                            repeated,
                        );
                    },
                    digest: warningsOf,
                    cost: identity,
                }),
            ],
        );
    });

    it('preset and each rule alone over pinned sheets', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const files = Array.sort(yield* fs.glob(PathFilter.select('**/*.css'), { root: FIXTURES }), Order.String);
            const packages = Map.groupBy(files, (file) => file.split(sep)[0]);
            const sheets = yield* Effect.forEach(
                packages
                    .values()
                    .toArray()
                    .flatMap((members) => members.map((member) => ({ file: join(FIXTURES, member), references: members.map((peer) => join(FIXTURES, peer)) }))),
                (sheet) => Effect.map(fs.readFileString(sheet.file), (code) => ({ ...sheet, code })),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, [[sheets.length, sheets]], (workload) => [
                    workload('stylelint.lint preset with package references sheets', { work: (input) => lint(input, (references) => ({ ...taraz, referenceFiles: [{ files: [...references] }] })), verify: verifyLint, digest: warningsOf }),
                    ...taraz.plugins.map((plugin) => workload(`stylelint.lint ${plugin.ruleName} sheets`, { work: (input) => lint(input, () => ({ plugins: [plugin], rules: { [plugin.ruleName]: taraz.rules[plugin.ruleName] } })), verify: verifyLint, digest: warningsOf })),
                ]),
            );
        }).pipe(Effect.provide(layer), Effect.runPromise));
});
