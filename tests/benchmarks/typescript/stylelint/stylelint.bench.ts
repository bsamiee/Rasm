import { on } from 'node:events';
import { join, relative } from 'node:path';
import { Worker } from 'node:worker_threads';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Array, Effect, FileSystem, Order, PathFilter, Record, Schema, Struct } from 'effect';
import stylelint, { type Config, type LinterResult } from 'stylelint';
import taraz from 'stylelint-taraz';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = join(import.meta.dirname, 'fixtures');
const ENTRIES = ['stylelint-taraz', 'stylelint-taraz/theme-loader'];
const STRESS = {
    file: join(import.meta.dirname, 'stress.css'),
    code: [
        '@layer tokens, components;',
        '@custom-media --wide (width >= 48rem);',
        '@property --progress { syntax: "<number>"; inherits: false; initial-value: 0; }',
        '@function --step(--n <number>) returns <length> { result: calc(var(--n) * 4px); }',
        '@layer tokens { :root { --ink: oklch(24% 0.02 260deg); --surface: oklch(98% 0.01 260deg); } }',
        '@layer components {',
        ...Array.makeBy(500, (index) => `  .card-${index} { color: var(--ink); background: var(--surface); display: grid; grid-template-columns: minmax(0, 1fr); padding: --step(2); }`),
        '}',
    ].join('\n'),
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeCold = Schema.decodeUnknownSync(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), exported: Schema.String })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const linted = <S extends { readonly file: string; readonly code: string }>(sheets: readonly S[], config: (sheet: S) => Config) => ({
    work: () => Promise.all(Array.map(sheets, (sheet) => stylelint.lint({ code: sheet.code, codeFilename: sheet.file, config: config(sheet) }))),
    validate: (runs: readonly LinterResult[]) => {
        assert.deepStrictEqual(
            runs.map(({ results }) => results.map(({ source, ignored }) => [source, ignored ?? false])),
            sheets.map(({ file }) => [[file, false]]),
        );
        assert.deepStrictEqual(
            Array.flatMap(runs, ({ results }) => Array.flatMap(results, ({ invalidOptionWarnings, parseErrors }) => [...invalidOptionWarnings, ...parseErrors])),
            [],
        );
    },
    fingerprint: (runs: readonly LinterResult[]) => runs.flatMap(({ results }) => results.map(({ source, warnings }) => [relative(import.meta.dirname, source ?? ''), warnings.map(({ rule, line, column, text }) => [rule, line, column, text])])),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz', () => {
    it('cold import of each entry measured inside a fresh worker', ({ bench, signal }) =>
        Effect.gen(function* () {
            const exported = yield* Effect.forEach(ENTRIES, (specifier) => Effect.promise(() => import(specifier).then((module: Record.ReadonlyRecord<string, unknown>) => Record.keys(module).join(','))));
            yield* Effect.promise(() =>
                bench.compare(
                    ...Array.map(Array.zip(ENTRIES, exported), ([specifier, names]) =>
                        BenchmarkCase.async(bench, `import ${specifier} cold`, {
                            work: async () => {
                                await using worker = new Worker(new URL('cold-import.worker.ts', import.meta.url), { workerData: specifier, execArgv: [] });
                                await using replies = on(worker, 'message', { close: ['exit'], signal });
                                const reply = await replies.next();
                                assert.strictEqual(reply.done, false, `${specifier} worker exited before reporting its import`);
                                return Array.headNonEmpty(decodeCold(reply.value));
                            },
                            validate: (loaded) => assert.strictEqual(loaded.exported, names),
                            fingerprint: Struct.get('exported'),
                        }),
                    ),
                ),
            );
        }).pipe(Effect.runPromise));

    it('preset and each rule alone over pinned sheets', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const packages = yield* Effect.filter(Array.sort(yield* fs.readDirectory(FIXTURES), Order.String), (entry) => Effect.map(fs.stat(join(FIXTURES, entry)), ({ type }) => type === 'Directory'));
            const sheets = Array.flatten(
                yield* Effect.forEach(packages, (owner) =>
                    Effect.gen(function* () {
                        const files = Array.map(Array.sort(yield* fs.glob(PathFilter.select('**/*.css'), { root: join(FIXTURES, owner) }), Order.String), (file) => join(FIXTURES, owner, file));
                        return yield* Effect.forEach(files, (file) => Effect.map(fs.readFileString(file), (code) => ({ file, code, references: { referenceFiles: [{ files }] } })));
                    }),
                ),
            );
            assert.isNotEmpty(sheets, 'pinned Stylelint corpus');
            yield* Effect.promise(() =>
                bench.compare(
                    BenchmarkCase.async(
                        bench,
                        'stylelint.lint preset over pinned sheets',
                        linted(sheets, () => taraz),
                    ),
                    BenchmarkCase.async(
                        bench,
                        'stylelint.lint preset with package reference files over pinned sheets',
                        linted(sheets, ({ references }) => ({ ...taraz, ...references })),
                    ),
                    BenchmarkCase.async(
                        bench,
                        'stylelint.lint preset over 500-rule sheet',
                        linted([STRESS], () => taraz),
                    ),
                    ...Array.map(taraz.plugins, (plugin) =>
                        BenchmarkCase.async(
                            bench,
                            `${plugin.ruleName} over pinned sheets`,
                            linted(sheets, () => ({ plugins: [plugin], rules: { [plugin.ruleName]: taraz.rules[plugin.ruleName] } })),
                        ),
                    ),
                ),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
