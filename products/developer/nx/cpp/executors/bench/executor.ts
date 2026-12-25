import { basename, join } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Record, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { GoogleBenchmark } from '#/executors/bench/google-benchmark';

// --- [VALUES] --------------------------------------------------------------------------

const ONCE = ['--benchmark_dry_run=false', '--benchmark_repetitions=1'] as const;
const COUNTING_FLAGS = [...ONCE, '--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const benchExecutor = benchmarkExecutor(
    {
        description: 'Runs Release Google Benchmark executables of the workspace and of its merge base in interleaved rounds of a timed and an allocation-counting process',
        options: {
            tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
            preset: Schema.NonEmptyString.annotate({ description: 'Configure preset of the build target, which the merge-base checkout configures before its build' }),
            minTime: executor.withDefault(Schema.Finite.check(Schema.isGreaterThan(0)), 0.1, 'Seconds each case runs in one timed process'),
            minWarmupTime: executor.withDefault(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Seconds each case warms up in one timed process'),
        },
        thresholds: { instructionMinDeltaRatio: 0.01, noiseFloorNs: 0, tailRatio: 0, allocTolerance: 0.01, allocToleranceBytes: 64 },
    },
    Effect.fnUntraced(function* ({ tree, preset, minTime, minWarmupTime, __unparsed__: words }, { root, project }) {
        const buildExecutables = Effect.fnUntraced(function* (checkout: string) {
            const { benchmarks } = yield* Effect.flatMap(new CMakeTree({ workspaceRoot: checkout, tree }).open(preset), ({ member }) => member(project));
            return Record.fromIterableWith(benchmarks, (executable) => [basename(executable).replace(/\.exe$/iv, ''), executable]);
        }, Effect.scoped);
        const missing = (expected: string) => () => BenchmarkError.of({ _tag: 'Missing', expected }, project.name);
        const executables = yield* Effect.map(buildExecutables(root), Record.keys).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, missing(`Google Benchmark executables of preset ${preset}`)));
        const prepare = Effect.fnUntraced(function* ({ root: checkout, environment }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, suite: string) {
            const executable = yield* Effect.flatMap(buildExecutables(checkout), (paths) => Effect.fromNullishOr(paths[suite])).pipe(Effect.mapError(missing(`executable ${suite} in ${checkout}`)));
            const measure = Effect.fnUntraced(function* (report: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string> = {}) {
                yield* runProcess([executable, ...words, ...flags, `--benchmark_out=${report}`, '--benchmark_out_format=json'], { cwd: checkout, env: { ...environment, ...counting } });
                return yield* NxWorkspace.decodeFile(GoogleBenchmark.Json, report);
            });
            return Effect.fnUntraced(function* ({ folder }: { readonly folder: string }) {
                const timed = yield* measure(join(folder, 'timed.json'), [...ONCE, `--benchmark_min_time=${minTime}s`, `--benchmark_min_warmup_time=${minWarmupTime}`]);
                const { countingEnvironment, distortions, measurement } = timed;
                yield* distortions.length === 0 ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: 'a timed run needs nominal thermal state, external power, and Low Power Mode off', findings: distortions }, suite);
                return Record.isEmptyReadonlyRecord(countingEnvironment)
                    ? measurement
                    : yield* measure(join(folder, 'counted.json'), COUNTING_FLAGS, countingEnvironment).pipe(
                          Effect.filterOrFail(
                              ({ isCounting }) => isCounting,
                              () => BenchmarkError.of({ _tag: 'Refused', detail: 'the counting process requires active benchmark allocation hooks', findings: Record.collect(countingEnvironment, (name, value) => `${name}=${value}`) }, suite),
                          ),
                          Effect.map((counted) => timed.withCounts(counted)),
                      );
            });
        });
        return { ecosystem: 'cpp', executables, prepare };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchExecutor };
