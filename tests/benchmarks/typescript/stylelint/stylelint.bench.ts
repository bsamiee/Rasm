import { once } from 'node:events';
import { join } from 'node:path';
import { Worker } from 'node:worker_threads';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Array, Effect, FileSystem, Function, Order, PathFilter, Predicate, Record, Result, Schema, Struct } from 'effect';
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

const decodeCold = Schema.decodeUnknownEffect(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), exported: Schema.String })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = <S extends { readonly file: string; readonly code: string }>(sheets: readonly S[], config: (sheet: S) => Config) => Promise.all(Array.map(sheets, (sheet) => stylelint.lint({ code: sheet.code, codeFilename: sheet.file, config: config(sheet) })));

const linted = {
    validate: (runs: readonly LinterResult[]) => {
        assert.isTrue(Array.every(runs, ({ results }) => results.length === 1));
        assert.deepStrictEqual(
            Array.flatMap(runs, ({ results }) => Array.flatMap(results, ({ invalidOptionWarnings, parseErrors }) => [...invalidOptionWarnings, ...parseErrors])),
            [],
        );
    },
    fingerprint: (runs: readonly LinterResult[]) => Array.flatMap(runs, ({ results }) => Array.flatMap(results, ({ warnings }) => Array.map(warnings, ({ rule, line, column }) => `${rule}:${line}:${column}`))),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('stylelint-taraz', () => {
    it('cold import of each entry measured inside a fresh worker', ({ bench }) =>
        Effect.gen(function* () {
            const exported = yield* Effect.forEach(ENTRIES, (specifier) => Effect.promise(() => import(specifier).then((module: Record.ReadonlyRecord<string, unknown>) => Record.keys(module).join(','))));
            yield* Effect.promise(() =>
                bench.compare(
                    ...Array.map(Array.zip(ENTRIES, exported), ([specifier, names]) =>
                        BenchmarkCase.async(bench, `import ${specifier} cold`, {
                            work: () =>
                                Effect.runPromise(
                                    Effect.acquireUseRelease(
                                        Effect.sync(() => new Worker(new URL('cold-import.worker.ts', import.meta.url), { workerData: specifier, execArgv: [] })),
                                        (worker) => Effect.promise<unknown>(() => once(worker, 'message')).pipe(Effect.flatMap(decodeCold), Effect.map(Array.headNonEmpty)),
                                        (worker) => Effect.promise(() => worker.terminate()),
                                    ),
                                ),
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
            const named = Array.filterMap(taraz.plugins, (plugin) => ('ruleName' in plugin ? Result.succeed(plugin) : Result.fromNullishOr(plugin.default, Function.constVoid)));
            assert.strictEqual(named.length, taraz.plugins.length);
            assert.deepStrictEqual(
                Array.filter(named, ({ ruleName }) => Predicate.isNullish(taraz.rules[ruleName])),
                [],
            );
            yield* Effect.promise(() =>
                bench.compare(
                    BenchmarkCase.async(bench, 'stylelint.lint preset over pinned sheets', { work: () => lint(sheets, () => taraz), ...linted }),
                    BenchmarkCase.async(bench, 'stylelint.lint preset with package reference files over pinned sheets', { work: () => lint(sheets, ({ references }) => ({ ...taraz, ...references })), ...linted }),
                    BenchmarkCase.async(bench, 'stylelint.lint preset over 500-rule sheet', { work: () => lint([STRESS], () => taraz), ...linted }),
                    ...Array.map(named, (plugin) => BenchmarkCase.async(bench, `${plugin.ruleName} over pinned sheets`, { work: () => lint(sheets, () => ({ plugins: [plugin], rules: { [plugin.ruleName]: taraz.rules[plugin.ruleName] } })), ...linted })),
                ),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
