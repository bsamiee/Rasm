import { execFile } from 'node:child_process';
import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Array, Effect, FileSystem, Formatter, Option, PathFilter, Record, Schema, Struct } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import manifest from 'oxlint/package.json' with { type: 'json' };
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = join(import.meta.dirname, 'fixtures');
const OXLINT = join(dirname(fileURLToPath(import.meta.resolve('oxlint/package.json'))), manifest.bin.oxlint);
const PLUGIN = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'));
const BASELINE = { plugins: [], categories: { correctness: 'off' } };

// --- [MODELS] --------------------------------------------------------------------------

const decodeReport = Schema.decodeUnknownSync(
    Schema.fromJsonString(
        Schema.Struct({
            diagnostics: Schema.Array(Schema.Struct({ code: Schema.TemplateLiteralParser([Schema.String, '(', Schema.String, ')']), filename: Schema.String, labels: Schema.Array(Schema.Struct({ span: Schema.Struct({ line: Schema.Int, column: Schema.Int }) })) })),
            number_of_files: Schema.Int,
            number_of_rules: Schema.Int,
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = promisify<typeof execFile.__promisify__>(execFile);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('oxlint-plugin-taraz', () => {
    it('oxlint --threads=1 process run per call with each JS plugin rule alone against no plugin', ({ bench }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const sources = yield* fs.glob(PathFilter.select('**/*.ts'), { root: FIXTURES });
            const folder = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-bench-oxlint-' });
            const registered = yield* Effect.forEach(
                [{ label: 'oxlint without plugin', rule: Option.none<string>(), config: BASELINE }, ...Array.map(Record.keys(plugin.rules), (rule) => ({ label: `${plugin.meta.name}/${rule}`, rule: Option.some(rule), config: { ...BASELINE, jsPlugins: [PLUGIN], rules: { [`${plugin.meta.name}/${rule}`]: 'warn' } } }))],
                ({ label, rule, config }, index) =>
                    Effect.gen(function* () {
                        const path = join(folder, `${index}.json`);
                        yield* fs.writeFileString(path, Formatter.formatJson(config));
                        return BenchmarkCase.async(bench, `${label} over pinned sources`, {
                            work: () => run(process.execPath, [OXLINT, '--threads=1', `--config=${path}`, '--disable-nested-config', '--format=json', FIXTURES], { cwd: FIXTURES, encoding: 'utf-8' }).then(Struct.get('stdout')),
                            validate: (stdout) => {
                                const report = decodeReport(stdout);
                                assert.strictEqual(report.number_of_files, sources.length);
                                assert.strictEqual(report.number_of_rules, Option.match(rule, { onNone: () => 0, onSome: () => 1 }));
                                assert.deepStrictEqual(
                                    Array.filter(report.diagnostics, ({ code }) => !Option.contains(rule, code[2])),
                                    [],
                                );
                            },
                            fingerprint: (stdout) => Array.map(decodeReport(stdout).diagnostics, ({ code, filename, labels }) => [code.join(''), relative(FIXTURES, filename), Array.map(labels, ({ span }) => [span.line, span.column])]),
                        });
                    }),
            );
            yield* Effect.promise(() => bench.compare(...registered));
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
