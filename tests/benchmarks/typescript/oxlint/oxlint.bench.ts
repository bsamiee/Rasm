import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Duration, Effect, FileSystem, Formatter, PathFilter, Record, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import plugin from 'oxlint-plugin-taraz';
import manifest from 'oxlint/package.json' with { type: 'json' };
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const FIXTURES = join(import.meta.dirname, 'fixtures');
const OXLINT = join(dirname(fileURLToPath(import.meta.resolve('oxlint/package.json'))), manifest.bin.oxlint);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(
    Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.String, filename: Schema.String, labels: Schema.Array(Schema.Struct({ span: Schema.Struct({ line: Schema.Int, column: Schema.Int }) })) })), number_of_files: Schema.Int, number_of_rules: Schema.Int })),
);

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('oxlint-plugin-taraz', () => {
    it('oxlint process over pinned sources with every plugin rule', ({ bench, signal }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const run = Effect.runPromiseWith(yield* Effect.context());
            const sources = yield* fs.glob(PathFilter.select('**/*.ts'), { root: FIXTURES });
            const config = join(yield* fs.makeTempDirectoryScoped({ prefix: 'bench-oxlint-' }), 'config.json');
            const rules = Record.keys(plugin.rules);
            yield* fs.writeFileString(config, Formatter.formatJson({ plugins: [], categories: { correctness: 'off' }, jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], rules: Record.fromIterableWith(rules, (rule) => [`${plugin.meta.name}/${rule}`, 'warn']) }));
            yield* Effect.promise(() =>
                Workload.measure(bench, [[sources.length, FIXTURES]], (workload) => [
                    workload('oxlint every rule sources', {
                        work: (cwd) =>
                            run(
                                ChildProcess.make(process.execPath, [OXLINT, '--threads=1', `--config=${config}`, '--disable-nested-config', '--format=json', cwd], { cwd }).pipe(
                                    spawner.spawn,
                                    Effect.flatMap(({ stdout, exitCode }) => Effect.all({ stdout: stdout.pipe(Stream.decodeText, Stream.mkString), exitCode }, { concurrency: 'unbounded' })),
                                    Effect.scoped,
                                    Effect.timed,
                                    Effect.map(([elapsed, output]) => ({ ...output, overriddenDuration: Duration.toMillis(elapsed) })),
                                ),
                                { signal },
                            ),
                        verify: ({ stdout, exitCode }) => {
                            assert.strictEqual(exitCode, 0);
                            const report = decodeReport(stdout);
                            assert.deepStrictEqual([report.number_of_files, report.number_of_rules], [sources.length, rules.length]);
                        },
                        digest: ({ stdout }, cwd) => decodeReport(stdout).diagnostics.map(({ code, filename, labels }) => [code, relative(cwd, filename), labels.map(({ span }) => [span.line, span.column])]),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
