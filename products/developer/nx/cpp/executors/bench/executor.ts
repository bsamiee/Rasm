import { basename, join } from 'node:path';
import process from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Record, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { Report } from '#/executors/bench/report';

// --- [VALUES] --------------------------------------------------------------------------

const GPU_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;
const ONCE = ['--benchmark_dry_run=false', '--benchmark_repetitions=1'] as const;
const COUNTING_FLAGS = [...ONCE, '--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Side = { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly executable: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (findings: readonly string[], detail: string, subject: string) => Array.match(findings, { onEmpty: () => Effect.void, onNonEmpty: (items) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail, findings: items }, subject)) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runBench = benchmarkExecutor(
    {
        description: 'Runs Release Google Benchmark executables of the workspace and of its merge base in interleaved rounds of a timed and an allocation-counting process',
        options: {
            tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
            preset: Schema.NonEmptyString.annotate({ description: 'Configure preset of the build target, which the merge-base checkout configures before its build' }),
            minTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThan(0)), 0.1, 'Seconds each case runs in one timed process'),
            minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Seconds each case warms up in one timed process'),
        },
        thresholds: { instructionMinDeltaRatio: 0.01, noiseFloorNs: 0, tailRatio: 0, allocTolerance: 0.01, allocToleranceBytes: 64 },
    },
    function* ({ tree, preset, minTime, minWarmupTime, __unparsed__: words }, { root, project }) {
        yield* refuse(
            GPU_DIAGNOSTICS.filter((name) => !['', '0', undefined].includes(process.env[name])),
            'a measured run refuses Metal validation, capture, and HUD variables',
            project.name,
        );
        const built = Effect.fnUntraced(function* (at: string) {
            const { benchmarks } = yield* Effect.flatMap(new CMakeTree({ workspaceRoot: at, tree }).open(preset), ({ member }) => member(project));
            return Record.fromIterableWith(benchmarks, (executable) => [basename(executable).replace(/\.exe$/iv, ''), executable]);
        }, Effect.scoped);
        const timedFlags = [...ONCE, `--benchmark_min_time=${minTime}s`, `--benchmark_min_warmup_time=${minWarmupTime}`];
        const suites = yield* Effect.map(built(root), Record.keys).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, () => BenchmarkError.of({ _tag: 'Missing', expected: `Google Benchmark executables of preset ${preset}` }, project.name)));
        const invoke = Effect.fnUntraced(function* ({ root: at, environment, executable }: Side, report: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string>) {
            yield* runProcess([executable, ...words, ...flags, `--benchmark_out=${report}`, '--benchmark_out_format=json'], { cwd: at, env: { ...environment, ...counting } });
            return yield* NxWorkspace.decodeFile(Report.Json, report);
        });
        const round = Effect.fnUntraced(function* (side: Side, suite: string, folder: string) {
            const timed = yield* invoke(side, join(folder, 'timed.json'), timedFlags, {});
            yield* refuse(timed.conditions, 'a timed run needs nominal thermal state, external power, and Low Power Mode off', suite);
            return Record.isEmptyReadonlyRecord(timed.environment)
                ? timed.measurement
                : yield* invoke(side, join(folder, 'counted.json'), COUNTING_FLAGS, timed.environment).pipe(
                      Effect.filterOrFail(
                          ({ counting }) => counting === 'true',
                          () => BenchmarkError.of({ _tag: 'Refused', detail: 'the counting process requires active benchmark allocation hooks', findings: Record.collect(timed.environment, (name, value) => `${name}=${value}`) }, suite),
                      ),
                      Effect.map((counted) => timed.beside(counted)),
                  );
        });
        return {
            ecosystem: 'cpp',
            suites,
            prepare: (checkout, suite) =>
                built(checkout.root).pipe(
                    Effect.flatMap((executables) => Effect.fromNullishOr(executables[suite])),
                    Effect.map((executable) => ({ ...checkout, executable })),
                ),
            measure: (side, { suite, folder }) => round(side, suite, folder),
        };
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
