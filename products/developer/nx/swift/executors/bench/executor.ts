import { basename, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Cause, Config, Console, Effect, FileSystem, Match, Option, Record, Schema, Stream, String, Struct } from 'effect';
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
const UNITS: Record.ReadonlyRecord<string, 'ns' | 'bytes'> = { ns: 'ns', bytes: 'bytes' };
const METRICS: Record.ReadonlyRecord<string, { readonly name: string; readonly unit?: 'ns' | 'bytes'; readonly budget: 'latency' | 'ceiling' | 'instructions' | 'zero-tolerance' }> = {
    wallClock: { name: 'wall_ns', unit: 'ns', budget: 'latency' },
    cpuTotal: { name: 'cpu_ns', unit: 'ns', budget: 'latency' },
    mallocCountTotal: { name: 'alloc_count', budget: 'ceiling' },
    mallocBytesCount: { name: 'alloc_bytes', unit: 'bytes', budget: 'ceiling' },
    memoryLeakedBytes: { name: 'live_bytes', unit: 'bytes', budget: 'zero-tolerance' },
    retainCount: { name: 'retain_count', budget: 'ceiling' },
    releaseCount: { name: 'release_count', budget: 'ceiling' },
    retainReleaseDelta: { name: 'retain_release_delta', budget: 'zero-tolerance' },
    instructions: { name: 'instructions', budget: 'instructions' },
};
const REQUIRED = {
    instructions: ['instructions'],
    counted: ['alloc_count', 'alloc_bytes', 'live_bytes', 'retain_count', 'release_count', 'retain_release_delta'],
    timed: ['wall_ns', 'cpu_ns'],
    smoke: ['wall_ns'],
    stacks: [],
} as const satisfies Record<keyof typeof MODES, readonly string[]>;

// --- [MODELS] --------------------------------------------------------------------------

const Displays = Schema.fromJsonString(Schema.Struct({ SPDisplaysDataType: Schema.NonEmptyArray(Schema.Struct({ sppci_model: Schema.NonEmptyString, sppci_cores: Schema.NonEmptyString })) }));
const Identity = Schema.Struct({ target: Schema.NonEmptyString, name: Schema.NonEmptyString });
const ExportName = Schema.Struct({ ...Identity.fields, metric: Schema.NonEmptyString });
const decodeDisplays = Schema.decodeEffect(Displays);
const decodeIdentity = Schema.decodeUnknownOption(Identity);
const decodeExportName = Schema.decodeUnknownEffect(ExportName);
const decodeValues = Schema.decodeUnknownEffect(Schema.NonEmptyArray(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThanOrEqualTo(0))));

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
        const label = UNIT_LABEL.exec(header)?.groups?.['label'];
        const native = METRICS[metric];
        const inferred = UNITS[METRIC_SUFFIX.exec(metric)?.groups?.['suffix'] ?? ''] ?? (label === 'ns' ? label : undefined);
        const unit = native === undefined ? inferred : native.unit;
        const unscaled = native?.unit === 'ns' ? label === 'ns' : label === undefined || label === '#' || (label === 'ns' && unit === 'ns');
        yield* unscaled && header.length > 0 ? Effect.void : Effect.fail(new Cause.UnknownError(header, 'Expected an unscaled histogram sample header'));
        const samples = yield* decodeValues(lines.filter(String.isNonEmpty));
        const canonical = native?.name ?? metric;
        return { target, name, metric: canonical, series: { samples, polarity: Suite.inferPolarity(canonical), budget: native?.budget ?? (unit === 'bytes' ? ('ceiling' as const) : ('latency' as const)), sampling: 'sampled' as const, ...(unit !== undefined && { unit }) } };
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
    return { mode, label: basename(folder), folder, rows, failed };
});

const decodeRuns = Effect.fnUntraced(function* (runs: readonly Effect.Success<ReturnType<typeof decodeRun>>[], gpu?: string) {
    return yield* Array.match(
        runs.flatMap(({ rows, failed }) => [...rows, ...failed]),
        {
            onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'histogramSamples exports or reported failures', searched: runs.map(Struct.get('folder')) }, 'swift benchmark run')),
            onNonEmpty: (listed) =>
                Effect.forEach(Record.toEntries(Array.groupBy(listed, Struct.get('target'))), ([target, entries]) => {
                    const benchmarks = Array.dedupe(entries.map(Struct.get('name'))).map((name) => {
                        const held = runs.map(({ mode, label, rows, failed }) => ({
                            mode,
                            label,
                            rows: rows.filter((row) => row.target === target && row.name === name),
                            failed: failed.some((entry) => entry.target === target && entry.name === name),
                        }));
                        const metrics = Array.groupBy(
                            held.flatMap(({ mode, label, rows }) => rows.map(({ metric, series }) => ({ mode, label, metric, series }))),
                            Struct.get('metric'),
                        );
                        const faults = [
                            ...held.filter(Struct.get('failed')).map(({ label }) => `failed in ${label} run`),
                            ...held
                                .filter(({ failed }) => !failed)
                                .flatMap(({ mode, label, rows }) => [
                                    ...Array.difference(REQUIRED[mode], rows.map(Struct.get('metric'))).map((metric) => `${metric} missing from ${label} export`),
                                    ...(mode === 'smoke' && rows.some(({ series }) => series.samples.length !== 1) ? [`${label} must record one measured iteration`] : []),
                                ]),
                            ...Record.collect(metrics, (metric, measured) => {
                                const [first, ...rest] = measured;
                                const labels = new Set(measured.map(Struct.get('label')));
                                const expected = held.filter(({ mode }) => mode === first.mode);
                                return [
                                    ...(rest.some(({ mode }) => mode !== first.mode) ? [`${metric} measured in more than one mode`] : []),
                                    ...(labels.size === measured.length ? [] : [`${metric} repeated within one export`]),
                                    ...expected.filter(({ label, failed }) => !failed && !labels.has(label)).map(({ label }) => `${metric} missing from ${label} export`),
                                ];
                            }).flat(),
                        ];
                        return {
                            name,
                            metrics: Record.map(metrics, (measured) => {
                                const rounds = Array.map(measured, ({ series }) => series.samples);
                                return { ...measured[0].series, samples: Array.flatten(rounds), ...(rounds.length > 1 && { rounds }) };
                            }),
                            ...(Array.isReadonlyArrayNonEmpty(faults) ? { error: faults.join('; ') } : {}),
                        };
                    });
                    return NxWorkspace.decode(
                        Suite,
                        target,
                    )({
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
            mode: executor.defaulted(Schema.Literals(['bench', 'paired', 'smoke', 'stacks', 'executable']), 'bench', 'Count gate, paired timing, one smoke iteration per case, allocation stacks, or a companion executable'),
            target: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Regular expression selecting benchmark targets, each target a complete gated suite' }),
            executable: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Companion executable target run in release mode when mode is executable' }),
            outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root receiving one histogram sample folder per run and measured Suite JSON, a scoped temporary folder without it' }),
            rounds: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 5, 'Timing rounds when running without a baseline directory'),
            baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures'),
            dryRun: executor.dryRun,
            ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01 }),
        }).annotate({ description: 'Measures Swift Release benchmarks in isolated process rounds and gates count and paired timing regressions' }),
        function* ({ packagePath, mode, target, executable, outputDir, rounds, baseRef, dryRun, __unparsed__: words, ...gating }, { root, project }) {
            const cwd = join(root, packagePath);
            const scratch = resolve(root, (yield* SwiftPackage.scratch)(packagePath));
            const fs = yield* FileSystem.FileSystem;
            const gate = (suite: string, gpu?: string) => BenchGate.open({ root, ecosystem: 'swift', suite, gpu, diagnostic: mode !== 'bench', words, ...(outputDir !== undefined && { artifact: resolve(root, outputDir, `${suite}.json`) }), ...gating });
            const execute = Effect.fnUntraced(function* (argv: readonly [string, ...string[]], environment: string, directory: string) {
                const handle = yield* spawn(argv, { cwd: directory, env: yield* runSanitized.env({ BENCHMARK_MODE: environment }), stdin: 'inherit' });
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
            const head = { cwd, scratch };
            const invoke = (selected: keyof typeof MODES, exported: readonly string[], at = head) => {
                const { environment, traits, flags } = MODES[selected];
                const traited = SwiftPackage.traited(at.scratch, traits);
                const argv = ['swift', 'package', ...traited.flags, '--disable-sandbox', '--scratch-path', traited.scratch, '--force-resolved-versions', 'benchmark', ...flags, ...exported, ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]), ...words] as const;
                return dryRun ? Effect.as(Console.log(`would run: BENCHMARK_MODE=${environment} ${CommandLine.display(argv)}`), Option.none<readonly string[]>()) : Effect.asSome(execute(argv, environment, at.cwd));
            };
            const record = (selected: keyof typeof MODES, folder: string, at = head) => Effect.flatMap(invoke(selected, [...EXPORT_FLAGS, '--path', folder], at), (output) => Effect.transposeOption(Option.map(output, (lines) => decodeRun({ mode: selected, folder, output: lines }))));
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
                Match.when(Match.is('bench', 'paired'), (measured) =>
                    Effect.gen(function* () {
                        yield* Effect.flatMap(
                            instrumentation,
                            Array.match({
                                onEmpty: () => Effect.void,
                                onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Metal validation, capture, or HUD variables distort a measured run', findings }, project.name)),
                            }),
                        );
                        const gpu = project.data.metadata?.['host'] === Metal.host ? yield* gpuIdentity : undefined;
                        const opened = yield* gate(project.name, gpu);
                        const folder = outputDir === undefined ? yield* fs.makeTempDirectoryScoped() : resolve(root, outputDir, 'samples');
                        yield* dryRun ? Effect.void : fs.remove(folder, { recursive: true, force: true });
                        return yield* Match.value({ measured, dryRun }).pipe(
                            Match.when({ measured: 'paired', dryRun: true }, () => Console.log(`would compare Swift timing at HEAD and its merge base with ${baseRef}`)),
                            Match.when({ measured: 'paired' }, () =>
                                Effect.gen(function* () {
                                    yield* Array.isReadonlyArrayNonEmpty(words) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'paired benchmarking requires a complete suite', findings: words }, project.name)) : Effect.void;
                                    const { sha, tree } = yield* BenchGate.base({ root, ref: baseRef });
                                    const base = { cwd: join(tree, packagePath), scratch: join(tree, '.cache', packagePath, basename(scratch)) };
                                    const pair = (index: number) => {
                                        const previous = record('timed', join(folder, `base-${index + 1}`), base);
                                        const current = record('timed', join(folder, `head-${index + 1}`));
                                        return index % 2 === 0 ? Effect.all({ previous, current }) : Effect.map(Effect.all({ current, previous }), ({ current, previous }) => ({ previous, current }));
                                    };
                                    const first = yield* pair(0);
                                    const previews = yield* decodeRuns(Option.toArray(first.current), gpu);
                                    const count = Math.max(...previews.map((suite) => opened.required(suite, 'paired')));
                                    const pairs = [first, ...(yield* Effect.forEach(Array.makeBy(count, (index) => index).slice(1), pair))];
                                    const [baselines, candidates] = yield* Effect.all([decodeRuns(Array.getSomes(pairs.map(Struct.get('previous'))), gpu), decodeRuns(Array.getSomes(pairs.map(Struct.get('current'))), gpu)]);
                                    yield* Effect.forEach(
                                        candidates,
                                        (suite) =>
                                            Effect.gen(function* () {
                                                const baseline = yield* Effect.fromOption(
                                                    Array.findFirst(baselines, ({ suite: name }) => name === suite.suite),
                                                    () => NxError.of({ _tag: 'Missing', expected: 'Swift timing baseline in merge base' }, suite.suite),
                                                );
                                                const comparison = suite.suite === project.name ? opened : yield* gate(suite.suite, gpu);
                                                return yield* comparison.compare(new Suite({ ...baseline, host: { platform, arch, ...baseline.host, commit: sha } }), suite);
                                            }),
                                        { discard: true },
                                    );
                                }),
                            ),
                            Match.orElse(() =>
                                Effect.gen(function* () {
                                    const counts = (index: number) =>
                                        Effect.map(
                                            Effect.forEach(['instructions', 'counted'] as const, (phase) => record(phase, join(folder, index === 0 ? phase : `${phase}-${index + 1}`))),
                                            Array.getSomes,
                                        );
                                    const first = yield* counts(0);
                                    const stored = gating.baselinesDir !== undefined;
                                    const previews = stored && Array.isReadonlyArrayNonEmpty(first) ? yield* decodeRuns(first, gpu) : [];
                                    const rest = stored
                                        ? yield* Effect.forEach(Array.makeBy(Math.max(1, ...previews.map((suite) => opened.required(suite, 'stored'))), (index) => index).slice(1), counts)
                                        : [
                                              Array.getSomes(
                                                  yield* Effect.forEach(
                                                      Array.makeBy(rounds, (index) => index + 1),
                                                      (round) => record('timed', join(folder, `timed-${round}`)),
                                                  ),
                                              ),
                                          ];
                                    const runs = [...first, ...rest.flat()];
                                    yield* Effect.when(
                                        decodeRuns(runs, gpu).pipe(Effect.flatMap((suites) => Effect.forEach(suites, (suite) => Effect.flatMap(suite.suite === project.name ? Effect.succeed(opened) : gate(suite.suite, gpu), (comparison) => comparison.check(suite)), { discard: true }))),
                                        Effect.succeed(Array.isReadonlyArrayNonEmpty(runs)),
                                    );
                                }),
                            ),
                        );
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
