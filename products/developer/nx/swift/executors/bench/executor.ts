import { basename, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Config, Console, Effect, FileSystem, Match, Option, Record, Schema, Stream, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { Metal } from '#/metal';
import { runSanitized } from '#/run-sanitized';
import { SwiftPackage } from '#/swift-package';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = {
    instructions: { environment: 'instructions', traits: [], flags: [] },
    counted: { environment: 'counted', traits: ['AllocationCounting'], flags: [] },
    timed: { environment: 'timed', traits: [], flags: [] },
    smoke: { environment: 'smoke', traits: [], flags: [] },
    stacks: { environment: 'counted', traits: ['AllocationCounting'], flags: ['--allocation-stacks'] },
} as const satisfies Record<string, { readonly environment: string; readonly traits: readonly string[]; readonly flags: readonly string[] }>;
const REFUSAL = /^refused: (?<reason>.+)$/u;
const EXPORT_FLAGS = ['--format', 'histogramSamples', '--time-units', 'nanoseconds', '--no-progress', '--quiet'] as const;
const EXPORT_NAME = /^[^.]+\.(?<target>[^.]+)\.(?<name>.+)\.(?<metric>[^.]+)\.histogram\.samples\.tsv$/u;
const UNIT_LABEL = / \((?<label>[^()]+)\)$/u;
const METRIC_SUFFIX = /(?<!_per)_(?<suffix>[a-z]+)$/u;
const FAILED_ENTRY = /^(?<target>[^/]+)\/(?<name>.+)$/u;
const DERIVED = new Set(['throughput']);
const LABELS: Record.ReadonlyRecord<string, { readonly unit?: 'ns' }> = { ns: { unit: 'ns' }, '#': {} };
const SUFFIXES: Record.ReadonlyRecord<string, { readonly budget?: 'ceiling'; readonly unit: 'ns' | 'bytes' }> = { ns: { unit: 'ns' }, bytes: { budget: 'ceiling', unit: 'bytes' } };
const METRICS: Record.ReadonlyRecord<string, { readonly budget: 'ceiling' | 'instructions'; readonly unit?: 'bytes' }> = {
    ...Struct.Record(['peakMemoryResident', 'peakMemoryResidentDelta', 'peakMemoryVirtual', 'allocatedResidentMemory', 'mallocBytesCount', 'memoryLeakedBytes', 'readBytesPhysical', 'writeBytesPhysical'], { budget: 'ceiling', unit: 'bytes' } as const),
    ...Struct.Record(['mallocCountSmall', 'mallocCountLarge', 'mallocCountTotal', 'freeCountTotal', 'mallocFreeDelta', 'memoryLeaked', 'objectAllocCount', 'retainCount', 'releaseCount', 'retainReleaseDelta'], { budget: 'ceiling' } as const),
    instructions: { budget: 'instructions' },
};

// --- [MODELS] --------------------------------------------------------------------------

const Displays = Schema.fromJsonString(Schema.Struct({ SPDisplaysDataType: Schema.NonEmptyArray(Schema.Struct({ sppci_model: Schema.NonEmptyString, sppci_cores: Schema.NonEmptyString })) }));
const Identity = Schema.Struct({ target: Schema.NonEmptyString, name: Schema.NonEmptyString });
const ExportName = Schema.Struct({ ...Identity.fields, metric: Schema.NonEmptyString });
const decodeDisplays = Schema.decodeEffect(Displays);
const decodeIdentity = Schema.decodeUnknownOption(Identity);
const decodeExportName = Schema.decodeUnknownEffect(ExportName);
const decodeValues = Schema.decodeUnknownEffect(Schema.NonEmptyArray(Schema.FiniteFromString));

// --- [OPERATIONS] ----------------------------------------------------------------------

const gpuIdentity = run(['system_profiler', 'SPDisplaysDataType', '-json']).pipe(
    Effect.flatMap(({ stdout }) => decodeDisplays(stdout)),
    Effect.mapBoth({
        onSuccess: ({ SPDisplaysDataType: [{ sppci_model, sppci_cores }] }) => `${String.toLowerCase(sppci_model).replaceAll(/[^a-z0-9]+/gu, '-')}-${sppci_cores}-core`,
        onFailure: NxError.from({ _tag: 'Unavailable' }, 'GPU model and core count'),
    }),
);

const instrumentation = Effect.forEach(['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'], (name) =>
    Config.String(name).pipe(
        Config.option,
        Effect.map((value) =>
            value.pipe(
                Option.filter((held) => held !== '' && held !== '0'),
                Option.map((held) => `${name}=${held}`),
            ),
        ),
    ),
).pipe(Effect.map(Array.getSomes));

const decodeExport = Effect.fnUntraced(
    function* (folder: string, file: string) {
        const fs = yield* FileSystem.FileSystem;
        const { target, name, metric } = yield* decodeExportName(EXPORT_NAME.exec(file)?.groups);
        const [header = '', ...lines] = (yield* fs.readFileString(join(folder, file))).split('\n');
        const labelled = yield* Effect.fromOption(Record.get(LABELS, UNIT_LABEL.exec(header)?.groups?.['label'] ?? '#'));
        const samples = yield* decodeValues(lines.filter(String.isNonEmpty));
        const { budget, unit } = { ...SUFFIXES[METRIC_SUFFIX.exec(metric)?.groups?.['suffix'] ?? ''], ...METRICS[metric], ...labelled };
        return { target, name, metric, series: { samples, polarity: Suite.inferPolarity(metric), ...(budget !== undefined && { budget: budget === 'ceiling' && samples.every((value) => value === 0) ? ('zero-tolerance' as const) : budget }), ...(unit !== undefined && { unit }) } };
    },
    (effect, folder, file) => Effect.mapError(effect, NxError.from({ _tag: 'Undecodable', files: [join(folder, file)] }, file)),
);

const decodeRun = Effect.fnUntraced(function* ({ mode, folder, output }: { readonly mode: keyof typeof MODES; readonly folder: string; readonly output: readonly string[] }) {
    const files = (yield* NxWorkspace.list(folder)).filter((file) => !DERIVED.has(EXPORT_NAME.exec(file)?.groups?.['metric'] ?? '')).toSorted();
    const rows = yield* Effect.forEach(files, (file) => decodeExport(folder, file));
    const failed = Array.findFirstIndex(output, String.startsWith('The following benchmarks failed:')).pipe(
        Option.map((at) => Array.takeWhile(Array.dropWhile(output.slice(at + 1), String.isEmpty), (line) => String.isNonEmpty(line) && !line.startsWith('Writing to '))),
        Option.getOrElse(Array.empty<string>),
        Array.flatMap((line) => Option.toArray(decodeIdentity(FAILED_ENTRY.exec(line)?.groups))),
        Array.map(({ target, name }) => ({ target, name: name.replaceAll(/[ /]/gu, '_') })),
    );
    return { mode, label: basename(folder), rows, failed };
});

const decodeRuns = Effect.fnUntraced(function* (runs: readonly Parameters<typeof decodeRun>[0][], gpu?: string) {
    const decoded = yield* Effect.forEach(runs, decodeRun);
    return yield* Array.match(
        decoded.flatMap(({ rows, failed }) => [...rows, ...failed]),
        {
            onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'histogramSamples exports or reported failures', searched: runs.map(Struct.get('folder')) }, 'swift benchmark run')),
            onNonEmpty: (listed) =>
                Effect.forEach(Record.toEntries(Array.groupBy(listed, Struct.get('target'))), ([target, entries]) => {
                    const benchmarks = Array.dedupe(entries.map(Struct.get('name'))).map((name) => {
                        const held = decoded.map(({ mode, label, rows, failed }) => ({
                            mode,
                            label,
                            rows: rows.filter((row) => row.target === target && row.name === name),
                            failed: failed.some((entry) => entry.target === target && entry.name === name),
                        }));
                        const metrics = Array.groupBy(
                            held.flatMap(({ mode, rows }) => rows.map(({ metric, series }) => ({ mode, metric, series }))),
                            Struct.get('metric'),
                        );
                        const faults = [
                            ...held.filter(Struct.get('failed')).map(({ label }) => `failed in ${label} run`),
                            ...held.filter(({ rows, failed }) => !failed && rows.length === 0).map(({ label }) => `missing from ${label} export`),
                            ...Record.collect(metrics, (metric, measured) => ({ metric, modes: Array.dedupe(measured.map(Struct.get('mode'))) }))
                                .filter(({ modes }) => modes.length > 1)
                                .map(({ metric, modes }) => `${metric} measured in ${modes.join(' and ')} runs`),
                        ];
                        return {
                            name,
                            metrics: Record.map(metrics, (measured) => {
                                const rounds = Array.map(measured, ({ series }) => series.samples);
                                return { ...measured[0].series, samples: Array.flatten(rounds), ...(rounds.length > 1 && { rounds }) };
                            }),
                            ...(Array.isReadonlyArrayNonEmpty(faults) && { error: faults.join('; ') }),
                        };
                    });
                    return NxWorkspace.decode(Suite, target)({
                        ecosystem: 'swift',
                        suite: target,
                        host: { platform, arch, ...(gpu !== undefined && { gpu }) },
                        benchmarks,
                    });
                }),
        },
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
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
            const invoke = (selected: keyof typeof MODES, exported: readonly string[]) => {
                const { environment, traits, flags } = MODES[selected];
                const traited = SwiftPackage.traited(scratch, traits);
                const argv = ['swift', 'package', ...traited.flags, '--disable-sandbox', '--scratch-path', traited.scratch, '--force-resolved-versions', 'benchmark', ...flags, ...exported, ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]), ...words] as const;
                return dryRun ? Effect.as(Console.log(`would run: BENCHMARK_MODE=${environment} ${CommandLine.display(argv)}`), Option.none<readonly string[]>()) : Effect.asSome(execute(argv, environment));
            };
            const record = (selected: keyof typeof MODES, folder: string) =>
                Effect.map(
                    invoke(selected, [...EXPORT_FLAGS, '--path', folder]),
                    Option.map((output) => ({ mode: selected, folder, output })),
                );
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
                        const gpu = project.data.metadata?.['host'] === Metal.host ? yield* gpuIdentity : undefined;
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
    ),
    { modes: MODES },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
