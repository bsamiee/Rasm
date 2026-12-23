import { basename, join } from 'node:path';
import process from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { checkouts } from '@rasm/nx/checkouts';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, FileSystem, Option, Record, Ref, Schema, Struct } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { Report } from '#/executors/bench/report';

// --- [VALUES] --------------------------------------------------------------------------

const GPU_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;
const ONCE = ['--benchmark_dry_run=false', '--benchmark_repetitions=1'] as const;
const COUNTING_FLAGS = [...ONCE, '--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (findings: readonly string[], detail: string, subject: string) => Array.match(findings, { onEmpty: () => Effect.void, onNonEmpty: (items) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail, findings: items }, subject)) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runBench = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        preset: Schema.NonEmptyString.annotate({ description: 'Configure preset of the build target, which the merge-base checkout configures before its build' }),
        outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where the report of each executable is written' }),
        minTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThan(0)), 0.1, 'Seconds each case runs in one timed process'),
        minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Seconds each case warms up in one timed process'),
        ...checkouts.options,
        ...BenchGate.options({ minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, allocTolerance: 0.01, allocToleranceBytes: 64 }),
    }).annotate({ description: 'Runs Release Google Benchmark executables of the workspace and of its merge base in interleaved rounds of a timed and an allocation-counting process' }),
    function* ({ tree, preset, outputDir, base, minTime, minWarmupTime, __unparsed__: words, ...thresholds }, context) {
        const { root, project } = context;
        const fs = yield* FileSystem.FileSystem;
        yield* refuse(
            GPU_DIAGNOSTICS.filter((name) => !['', '0', undefined].includes(process.env[name])),
            'a measured run refuses Metal validation, capture, and HUD variables',
            project.name,
        );
        const measured = Effect.fnUntraced(function* (at: string) {
            const { leftOut, benchmarks } = yield* Effect.flatMap(new CMakeTree({ workspaceRoot: at, tree }).configure(preset), ({ member }) => member(project));
            return { leftOut, suites: Record.fromIterableWith(benchmarks, (executable) => [basename(executable).replace(/\.exe$/iv, ''), executable]) };
        }, Effect.scoped);
        const latest = yield* measured(root);
        yield* Option.match(latest.leftOut, { onNone: () => Effect.void, onSome: Cause.done });
        const checkout = yield* checkouts(context, { base });
        const sides = { base: { ...checkout.base, ...(yield* measured(checkout.base.root)) }, head: { ...checkout.head, ...latest } };
        const rounds = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-cpp-' });
        const timedFlags = [...ONCE, `--benchmark_min_time=${minTime}s`, `--benchmark_min_warmup_time=${minWarmupTime}`];
        yield* Effect.validate(
            Record.keys(latest.suites),
            Effect.fnUntraced(function* (suite) {
                const reported = yield* Ref.make<readonly Report[]>([]);
                const invoke = Effect.fnUntraced(function* ({ root: at, environment, suites }: (typeof sides)['head'], label: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string>) {
                    const outFile = join(rounds, `${suite}.${label}.json`);
                    const executable = yield* Effect.fromNullishOr(suites[suite]);
                    yield* run([executable, ...words, ...flags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: at, env: { ...environment, ...counting } });
                    return yield* Effect.flatMap(fs.readFileString(outFile), (text) => Report.decode(text, suite, outFile));
                });
                const round = Effect.fnUntraced(function* (side: (typeof sides)['head'], label: string) {
                    const timed = yield* invoke(side, label, timedFlags, {});
                    yield* refuse(timed.conditions, 'a timed run needs nominal thermal state, external power, and Low Power Mode off', suite);
                    return Record.isEmptyReadonlyRecord(timed.environment)
                        ? timed
                        : yield* invoke(side, `${label}.counted`, COUNTING_FLAGS, timed.environment).pipe(
                              Effect.filterOrFail(
                                  ({ counting }) => counting === 'true',
                                  () => BenchmarkError.of({ _tag: 'Refused', detail: 'the counting process requires active benchmark allocation hooks', findings: Record.collect(timed.environment, (name, value) => `${name}=${value}`) }, suite),
                              ),
                              Effect.map((ledger) => timed.beside(ledger)),
                          );
                });
                const gate = yield* BenchGate.open({ ecosystem: 'cpp', suite, artifact: join(root, outputDir, `${suite}.suite.json`), ...thresholds });
                yield* gate
                    .paired({
                        ...sides,
                        measure: (side, label) =>
                            round(side, label).pipe(
                                Effect.tap((report) => Effect.when(Ref.set(reported, [report]), Effect.succeed(side === sides.head))),
                                Effect.map(Struct.get('suite')),
                            ),
                    })
                    .pipe(
                        Effect.tapError(() =>
                            Ref.get(reported).pipe(
                                Effect.flatMap((reports) =>
                                    Effect.forEach(
                                        reports.flatMap((report) => report.suite.benchmarks.map(({ name }) => [name, ...report.causes(name)])).filter((lines) => lines.length > 1),
                                        (lines) => Console.log(lines.join('\n    ')),
                                        { discard: true },
                                    ),
                                ),
                            ),
                        ),
                    );
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
