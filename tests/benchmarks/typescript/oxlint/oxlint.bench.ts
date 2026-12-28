import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { extractCorpus } from '@rasm/bench/extract-corpus';
import { Workload } from '@rasm/bench/workload';
import { runProcess } from '@rasm/process/run';
import { Duration, Effect, FileSystem, Formatter, PathFilter, Record, Schema, Struct } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import manifest from 'oxlint/package.json' with { type: 'json' };
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const OXLINT = fileURLToPath(new URL(manifest.bin.oxlint, import.meta.resolve('oxlint/package.json')));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(
    Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.String, filename: Schema.String, labels: Schema.Array(Schema.Struct({ span: Schema.Struct({ line: Schema.Int, column: Schema.Int }) })) })), number_of_files: Schema.Int, number_of_rules: Schema.Int })),
);

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('oxlint-plugin-taraz', () => {
    it('oxlint process over pinned sources with every plugin rule', ({ bench, signal }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const run = Effect.runPromiseWith(yield* Effect.context<NodeServices>());
            const corpus = yield* extractCorpus(join(import.meta.dirname, 'fixtures'), 'ce8d5df2af667ebd9e2bd2c4cc617b7611ceb045');
            const sources = yield* fs.glob(PathFilter.select('**/*.ts'), { root: corpus });
            const config = join(yield* fs.makeTempDirectoryScoped({ prefix: 'bench-oxlint-' }), 'config.json');
            const rules = Record.keys(plugin.rules);
            yield* fs.writeFileString(config, Formatter.formatJson({ plugins: [], categories: { correctness: 'off' }, jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], rules: Record.fromIterableWith(rules, (rule) => [`${plugin.meta.name}/${rule}`, 'warn']) }));
            yield* Effect.promise(() =>
                Workload.measure(bench, [[sources.length, corpus]], (workload) => [
                    workload('oxlint every rule sources', {
                        work: (cwd) =>
                            run(
                                runProcess([execPath, OXLINT, '--threads=1', `--config=${config}`, '--disable-nested-config', '--no-ignore', '--format=json', cwd], { cwd }).pipe(
                                    Effect.map(Struct.get('stdout')),
                                    Effect.timed,
                                    Effect.map(([elapsed, stdout]) => ({ stdout, overriddenDuration: Duration.toMillis(elapsed) })),
                                ),
                                { signal },
                            ),
                        verify: ({ stdout }) => {
                            const report = decodeReport(stdout);
                            assert.deepStrictEqual([report.number_of_files, report.number_of_rules], [sources.length, rules.length]);
                        },
                        digest: ({ stdout }) => decodeReport(stdout).diagnostics.map(({ code, filename, labels }) => [code, filename, labels.map(({ span }) => [span.line, span.column])]),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
