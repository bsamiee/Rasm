import { join, resolve } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Config, Console, Effect, FileSystem, Match, Option, Schema, Stream, String } from 'effect';
import { CommandLine } from 'effect/process';
import { decodeRuns } from '#/executors/bench/decode';
import { BenchMode } from '#/executors/bench/mode';
import { runSanitized } from '#/run-sanitized';
import { SwiftPackage } from '#/swift-package';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSAL = /^refused: (?<reason>.+)$/u;
const GPU_HOST = 'metal';
const INSTRUMENTATION = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;
const EXPORT_FLAGS = ['--format', 'histogramSamples', '--time-units', 'nanoseconds', '--no-progress', '--quiet'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Displays = Schema.fromJsonString(Schema.Struct({ SPDisplaysDataType: Schema.NonEmptyArray(Schema.Struct({ sppci_model: Schema.NonEmptyString, sppci_cores: Schema.NonEmptyString })) }));
const decodeDisplays = Schema.decodeEffect(Displays);

// --- [OPERATIONS] ----------------------------------------------------------------------

const gpuIdentity = run(['system_profiler', 'SPDisplaysDataType', '-json']).pipe(
    Effect.flatMap(({ stdout }) => decodeDisplays(stdout)),
    Effect.map(({ SPDisplaysDataType: [{ sppci_model, sppci_cores }] }) => `${String.toLowerCase(sppci_model).replaceAll(/[^a-z0-9]+/gu, '-')}-${sppci_cores}-core`),
    Effect.mapError(NxError.from({ _tag: 'Unavailable' }, 'GPU model and core count')),
);

const instrumentation = Effect.forEach(INSTRUMENTATION, (name) =>
    Effect.map(Config.option(Config.String(name)), (value) =>
        value.pipe(
            Option.filter((held) => held !== '' && held !== '0'),
            Option.map((held) => `${name}=${held}`),
        ),
    ),
).pipe(Effect.map(Array.getSomes));

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        packagePath: Schema.NonEmptyString.annotate({ description: 'Swift package directory relative to the workspace root' }),
        mode: executor.defaulted(Schema.Literals(['bench', 'smoke', 'stacks', 'executable']), 'bench', 'Gated instructions, counted, and timed runs, a smoke run of one iteration each, an allocation stack run, or a companion executable run'),
        target: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Regular expression selecting benchmark targets, each target a complete gated suite' }),
        executable: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Companion executable target run in release mode when mode is executable' }),
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root receiving one histogram sample folder per run and measured Suite JSON, a scoped temporary folder without it' }),
        rounds: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 5, 'Timed runs, each a separate tool run starting every benchmark in a new process'),
        dryRun: executor.dryRun,
        ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01 }),
    }).annotate({ description: 'Runs Release ordo-one/benchmark targets once per measurement mode, decodes histogram sample exports into one Suite per target with timed rounds, and gates regressions via @rasm/nx/benchmark, or runs a companion benchmark executable' }),
    function* ({ packagePath, mode, target, executable, outputDir, rounds, dryRun, __unparsed__: words, ...gating }, { root, project }) {
        const cwd = join(root, packagePath);
        const scratch = resolve(root, (yield* SwiftPackage.scratch)(packagePath));
        const fs = yield* FileSystem.FileSystem;
        const gate = (suite: string, gpu?: string) => BenchGate.open({ root, ecosystem: 'swift', suite, gpu, diagnostic: mode !== 'bench', words, ...(outputDir !== undefined && { artifact: resolve(root, outputDir, `${suite}.json`) }), ...gating });
        const execute = Effect.fnUntraced(function* (argv: readonly [string, ...string[]], environment: string) {
            const handle = yield* spawn(argv, { cwd, env: yield* runSanitized.env({ BENCHMARK_MODE: environment }), stdin: 'inherit' });
            const lines = (stream: typeof handle.stdout, echo: (line: string) => Effect.Effect<void>) => stream.pipe(Stream.decodeText, Stream.splitLines, Stream.tap(echo), Stream.runCollect);
            const [output, errors, code] = yield* Effect.all([lines(handle.stdout, Console.log), lines(handle.stderr, Console.error), handle.exitCode], { concurrency: 'unbounded' });
            yield* Array.match(
                errors.flatMap((line) => Array.fromNullishOr(REFUSAL.exec(line)?.groups?.['reason'])),
                {
                    onEmpty: () => (code === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: `swift package benchmark exited ${code} in ${environment} mode` }, project.name))),
                    onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: `${environment} benchmark run refused by its host`, findings }, project.name)),
                },
            );
            return output;
        }, Effect.scoped);
        const invoke = (selected: keyof typeof BenchMode, exported: readonly string[]) => {
            const { environment, traits, flags } = BenchMode[selected];
            const traited = SwiftPackage.traited(scratch, traits);
            const argv = ['swift', 'package', ...traited.flags, '--disable-sandbox', '--scratch-path', traited.scratch, '--force-resolved-versions', 'benchmark', ...flags, ...exported, ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]), ...words] as const;
            return dryRun ? Effect.as(Console.log(`would run: BENCHMARK_MODE=${environment} ${CommandLine.display(argv)}`), Option.none<readonly string[]>()) : Effect.map(execute(argv, environment), Option.some);
        };
        const record = (selected: keyof typeof BenchMode, folder: string) => Effect.map(invoke(selected, [...EXPORT_FLAGS, '--path', folder]), Option.map((output) => ({ mode: selected, folder, output })));
        return yield* Match.value(mode).pipe(
            Match.when('executable', () =>
                Effect.fromNullishOr(executable).pipe(
                    Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'executable option when mode is executable' }, packagePath)),
                    Effect.flatMap((companion) => {
                        const argv = ['swift', 'run', '--scratch-path', scratch, '--force-resolved-versions', '-c', 'release', companion, ...words] as const;
                        return dryRun ? Console.log(`would run: ${CommandLine.display(argv)}`) : Effect.asVoid(runSanitized(argv, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }));
                    }),
                ),
            ),
            Match.when('bench', () =>
                Effect.gen(function* () {
                    yield* Effect.flatMap(
                        instrumentation,
                        Array.match({
                            onEmpty: () => Effect.void,
                            onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Metal validation, capture, or HUD variables distort a measured run', findings }, project.name)),
                        }),
                    );
                    const gpu = project.data.metadata?.['host'] === GPU_HOST ? yield* gpuIdentity : undefined;
                    const folder = outputDir === undefined ? yield* fs.makeTempDirectoryScoped() : resolve(root, outputDir, 'samples');
                    const plan = [{ selected: 'instructions', label: 'instructions' }, { selected: 'counted', label: 'counted' }, ...Array.makeBy(rounds, (round) => ({ selected: 'timed' as const, label: `timed-${round + 1}` }))] as const;
                    yield* dryRun ? Effect.void : fs.remove(folder, { recursive: true, force: true });
                    const runs = Array.getSomes(yield* Effect.forEach(plan, ({ selected, label }) => record(selected, join(folder, label))));
                    yield* Array.match(runs, {
                        onEmpty: () => Effect.void,
                        onNonEmpty: (measured) => decodeRuns(measured, gpu).pipe(Effect.flatMap((suites) => Effect.forEach(suites, (suite) => Effect.flatMap(gate(suite.suite, gpu), (opened) => opened.check(suite)), { discard: true }))),
                    });
                }).pipe(Effect.scoped),
            ),
            Match.when('smoke', () =>
                Effect.gen(function* () {
                    yield* gate(project.name);
                    const smoked = Option.toArray(yield* record('smoke', yield* fs.makeTempDirectoryScoped()));
                    const suites = Array.isReadonlyArrayNonEmpty(smoked) ? yield* decodeRuns(smoked) : [];
                    yield* Array.match(
                        suites.flatMap((suite) => suite.erroredEntries().map(({ benchmark, message }) => `${suite.suite}/${benchmark}: ${message}`)),
                        {
                            onEmpty: () => Effect.void,
                            onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'smoke run benchmarks failed', findings }, project.name)),
                        },
                    );
                }).pipe(Effect.scoped),
            ),
            Match.when('stacks', () => Effect.andThen(gate(project.name), Effect.asVoid(invoke('stacks', [])))),
            Match.exhaustive,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
