import { basename, join } from 'node:path';
import process from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Record, Ref, Schema, Struct } from 'effect';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { CMakeTree } from '#/cmake-tree';
import { Report } from '#/executors/bench/report';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GPU_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;
const ONCE = ['--benchmark_dry_run=false', '--benchmark_repetitions=1'] as const;
const DRY = ['--benchmark_dry_run=true'] as const;
const COUNTING_FLAGS = [...ONCE, '--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (findings: readonly string[], detail: string, subject: string) => Array.match(findings, { onEmpty: () => Effect.void, onNonEmpty: (items) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail, findings: items }, subject)) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBench = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        preset: Schema.NonEmptyString.annotate({ description: 'Configure preset of the build target, which the merge-base checkout configures before its build' }),
        executables: Schema.Array(Schema.String).check(Schema.isMinLength(1)).annotate({ description: 'Built benchmark executable paths relative to the workspace root' }),
        outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where the report of each executable is written' }),
        smoke: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Runs every case once as a Google Benchmark dry run and reports it with no comparison' }),
        base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD the comparison measures as its base, defaulting to the nx.json base' }),
        minTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThan(0)), 0.1, 'Seconds each case runs in one timed process'),
        minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Seconds each case warms up in one timed process'),
        ...BenchGate.options({ minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, allocTolerance: 0.01, allocToleranceBytes: 64 }),
    }).annotate({ description: 'Runs Release Google Benchmark executables of the workspace and of its merge base in interleaved rounds of a timed and an allocation-counting process, or runs the workspace once alone' }),
    function* ({ tree, preset, executables, outputDir, smoke, base, minTime, minWarmupTime, __unparsed__: words, ...thresholds }, context) {
        const { root, project, nxJsonConfiguration } = context;
        const fs = yield* FileSystem.FileSystem;
        const measured = smoke !== true;
        yield* refuse(
            GPU_DIAGNOSTICS.filter((name) => measured && !['', '0', undefined].includes(process.env[name])),
            'a measured run refuses Metal validation, capture, and HUD variables',
            project.name,
        );
        const rounds = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-cpp-' });
        const timedFlags = measured ? [...ONCE, `--benchmark_min_time=${minTime}s`, `--benchmark_min_warmup_time=${minWarmupTime}`] : DRY;
        const checkout = measured
            ? yield* BenchGate.base({
                  root,
                  ref: base ?? getBaseRef(nxJsonConfiguration),
                  prepare: (at) =>
                      Effect.acquireRelease(Effect.succeed(new CMakeTree({ workspaceRoot: at, tree })), ({ records }) => Effect.ignore(fs.remove(records, { recursive: true, force: true }))).pipe(
                          Effect.tap((source) => Effect.scoped(source.configure(preset))),
                          Effect.andThen(NxWorkspace.restore(context)(at)),
                      ),
              })
            : undefined;
        yield* Effect.validate(
            executables,
            Effect.fnUntraced(function* (executable) {
                const suite = basename(executable).replace(/\.exe$/iv, '');
                const latest = yield* Ref.make<readonly Report[]>([]);
                const invoke = Effect.fnUntraced(function* (at: string, label: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string>) {
                    const outFile = join(rounds, `${suite}.${label}.json`);
                    yield* run([join(at, executable), ...words, ...flags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: at, env: counting, ...(smoke === true && { stdout: 'inherit' as const, stderr: 'inherit' as const }) });
                    return yield* Effect.flatMap(fs.readFileString(outFile), (text) => Report.decode(text, suite, outFile));
                });
                const round = Effect.fnUntraced(function* (at: string, label: string) {
                    const timed = yield* invoke(at, label, timedFlags, {});
                    yield* refuse(measured ? timed.conditions : [], 'a timed run needs nominal thermal state, external power, and Low Power Mode off', suite);
                    return !measured || Record.isEmptyReadonlyRecord(timed.environment)
                        ? timed
                        : yield* invoke(at, `${label}.counted`, COUNTING_FLAGS, timed.environment).pipe(
                              Effect.filterOrFail(
                                  ({ counting }) => counting === 'true',
                                  () => BenchmarkError.of({ _tag: 'Refused', detail: 'the counting process requires active benchmark allocation hooks', findings: Record.collect(timed.environment, (name, value) => `${name}=${value}`) }, suite),
                              ),
                              Effect.map((ledger) => timed.beside(ledger)),
                          );
                });
                const gate = yield* BenchGate.open({ ecosystem: 'cpp', suite, artifact: join(root, outputDir, `${suite}.suite.json`), ...thresholds });
                yield* checkout === undefined
                    ? round(root, 'smoke').pipe(Effect.map(Struct.get('suite')), Effect.flatMap(gate.smoke))
                    : gate
                          .paired({
                              base: (index) => Effect.map(round(checkout.tree, `base.${index}`), Struct.get('suite')),
                              head: (index) =>
                                  round(root, `head.${index}`).pipe(
                                      Effect.tap((report) => Ref.set(latest, [report])),
                                      Effect.map(Struct.get('suite')),
                                  ),
                              baseCommit: checkout.sha,
                          })
                          .pipe(
                              Effect.tapError(() =>
                                  Ref.get(latest).pipe(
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
