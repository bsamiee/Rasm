import { join, resolve } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Console, Effect, FileSystem, Match, Option, Record, Schema, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';
import { SwiftPackage } from '#/swift-package';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXPORT_NAME = /^[^.]+\.(?<target>[^.]+)\.(?<name>.+)\.(?<metric>[^.]+)\.histogram\.samples\.tsv$/u;
const UNIT_LABEL = / \((?<label>[^()]+)\)$/u;
const LABELS = Record.fromEntries(
    (
        [
            ['ns', '#'],
            ['μs', 'K'],
            ['ms', 'M'],
            ['s', 'G'],
            ['ks', 'T'],
            ['Ms', 'P'],
        ] as const
    ).flatMap(
        ([time, count], power) =>
            [
                [time, { factor: 1000 ** power, timed: true }],
                [count, { factor: 1000 ** power, timed: false }],
            ] as const,
    ),
);
const METRICS: Record.ReadonlyRecord<string, { readonly budget: 'latency' | 'ceiling' | 'instructions'; readonly unit?: 'bytes' }> = {
    ...Struct.Record(['peakMemoryResident', 'peakMemoryResidentDelta', 'peakMemoryVirtual', 'allocatedResidentMemory', 'mallocBytesCount', 'memoryLeakedBytes'], { budget: 'ceiling', unit: 'bytes' } as const),
    ...Struct.Record(['mallocCountSmall', 'mallocCountLarge', 'mallocCountTotal', 'freeCountTotal', 'mallocFreeDelta', 'memoryLeaked', 'objectAllocCount', 'retainCount', 'releaseCount', 'retainReleaseDelta'], { budget: 'ceiling' } as const),
    instructions: { budget: 'instructions' },
};
const DIAGNOSTIC_FLAGS = { smoke: [], stacks: ['--allocation-stacks'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ExportName = Schema.Struct({ target: Schema.NonEmptyString, name: Schema.NonEmptyString, metric: Schema.NonEmptyString });
const Values = Schema.NonEmptyArray(Schema.FiniteFromString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeExport = Effect.fnUntraced(
    function* (folder: string, file: string) {
        const fs = yield* FileSystem.FileSystem;
        const path = join(folder, file);
        const { target, name, metric } = yield* Schema.decodeUnknownEffect(ExportName)(EXPORT_NAME.exec(file)?.groups);
        const [header = '', ...lines] = (yield* fs.readFileString(path)).split('\n');
        const scale = yield* Effect.fromOption(Record.get(LABELS, UNIT_LABEL.exec(header)?.groups?.['label'] ?? '#'));
        const { budget, unit } = Option.getOrElse(Record.get(METRICS, metric), () => ({ budget: 'latency', unit: undefined }) as const);
        const samples = Array.map(yield* Schema.decodeUnknownEffect(Values)(lines.filter(String.isNonEmpty)), (value) => value * scale.factor);
        const measured = scale.timed ? 'ns' : unit;
        return {
            target,
            name,
            metric,
            series: { samples, polarity: Suite.inferPolarity(metric), budget: budget === 'ceiling' && samples.every((value) => value === 0) ? ('zero-tolerance' as const) : budget, ...(measured !== undefined && { unit: measured }) },
        };
    },
    (effect, folder, file) => Effect.mapError(effect, NxError.from({ _tag: 'Undecodable', files: [join(folder, file)] }, file)),
);

const decodeSuites = Effect.fnUntraced(function* (folder: string) {
    const files = yield* NxWorkspace.list(folder).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'histogramSamples exports' }, folder)));
    const rows = yield* Effect.forEach(files.toSorted(), (file) => decodeExport(folder, file));
    return yield* Effect.forEach(Record.toEntries(Array.groupBy(rows, Struct.get('target'))), ([target, entries]) =>
        Schema.decodeEffect(Suite)({
            ecosystem: 'swift',
            suite: target,
            benchmarks: Record.toEntries(Array.groupBy(entries, Struct.get('name'))).map(([name, metrics]) => ({ name, metrics: Record.fromIterableWith(metrics, ({ metric, series }) => [metric, series] as const) })),
        }).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [folder] }, target))),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        packagePath: Schema.NonEmptyString.annotate({ description: 'Swift package directory relative to the workspace root' }),
        mode: executor.defaulted(Schema.Literals(['bench', 'smoke', 'stacks', 'executable']), 'bench', 'Gated histogram sample run, ungated smoke run, allocation stack run, or companion executable run'),
        target: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Regular expression selecting benchmark targets, each target a complete gated suite' }),
        executable: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Companion executable target run in release mode when mode is executable' }),
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root receiving histogram sample exports and measured Suite JSON, a scoped temporary folder without it' }),
        dryRun: executor.dryRun,
        ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01 }),
    }).annotate({ description: 'Runs Release ordo-one/benchmark targets, decodes histogram sample exports into one Suite per target, and gates regressions via @rasm/nx/benchmark, or runs a companion benchmark executable' }),
    function* ({ packagePath, mode, target, executable, outputDir, dryRun, __unparsed__: words, ...gating }, { root, project }) {
        const cwd = join(root, packagePath);
        const scratch = resolve(root, (yield* SwiftPackage.scratch)(packagePath));
        const spawn = (argv: readonly [string, ...string[]]) => (dryRun ? Console.log(`would run: ${CommandLine.display(argv)}`) : Effect.asVoid(runSanitized(argv, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })));
        const benchmark = (...flags: readonly string[]) => ['swift', 'package', '--disable-sandbox', '--scratch-path', scratch, '--force-resolved-versions', 'benchmark', ...flags, ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]), ...words] as const;
        const gate = (suite: string) => BenchGate.open({ root, ecosystem: 'swift', suite, diagnostic: mode !== 'bench', words, ...(outputDir !== undefined && { artifact: resolve(root, outputDir, `${suite}.json`) }), ...gating });
        return yield* Match.value(mode).pipe(
            Match.when('executable', () =>
                Effect.fromNullishOr(executable).pipe(
                    Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'executable option when mode is executable' }, packagePath)),
                    Effect.flatMap((companion) => spawn(['swift', 'run', '--scratch-path', scratch, '--force-resolved-versions', '-c', 'release', companion, ...words])),
                ),
            ),
            Match.when('bench', () =>
                Effect.gen(function* () {
                    const fs = yield* FileSystem.FileSystem;
                    const folder = outputDir === undefined ? yield* fs.makeTempDirectoryScoped() : resolve(root, outputDir, 'samples');
                    const argv = benchmark('--format', 'histogramSamples', '--path', folder, '--time-units', 'nanoseconds', '--no-progress', '--quiet');
                    yield* dryRun
                        ? spawn(argv)
                        : fs.remove(folder, { recursive: true, force: true }).pipe(
                              Effect.andThen(spawn(argv)),
                              Effect.andThen(decodeSuites(folder)),
                              Effect.flatMap((suites) => Effect.forEach(suites, (suite) => Effect.flatMap(gate(suite.suite), (opened) => opened.check(suite)), { discard: true })),
                          );
                }).pipe(Effect.scoped),
            ),
            Match.orElse((diagnostic) => Effect.andThen(gate(project.name), spawn(benchmark(...DIAGNOSTIC_FLAGS[diagnostic])))),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
