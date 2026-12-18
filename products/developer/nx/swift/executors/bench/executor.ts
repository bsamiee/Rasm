import { basename, join, resolve } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Cause, Config, Console, Effect, FileSystem, Function, Iterable, Match, Number, Option, Record, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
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
const REFUSAL = /^refused: (?<reason>.+)$/v;
const EXPORT_FLAGS = ['--format', 'histogramSamples', '--time-units', 'nanoseconds', '--no-progress', '--quiet'] as const;
const EXPORT_NAME = /^[^.]+\.(?<target>[^.]+)\.(?<name>.+)\.(?<metric>[^.]+)\.histogram\.samples\.tsv$/v;
const UNIT_LABEL = / \((?<label>[^\(\)]+)\)$/v;
const METRIC_SUFFIX = /(?<!_per)_(?<suffix>[a-z]+)$/v;
const FAILED_ENTRY = /^(?<target>[^\/]+)\/(?<name>.+)$/v;
const EXPORT_FAILURE = /^(?:Failed to (?:close fd for|open file|write to file)|Lacking permissions to write to) /v;
const UNITS: Record.ReadonlyRecord<string, 'ns' | 'bytes'> = { ns: 'ns', bytes: 'bytes' };
const METRICS: Record.ReadonlyRecord<string, { readonly name: string; readonly unit?: 'ns' | 'bytes'; readonly budget: 'latency' | 'ceiling' | 'instructions' | 'zero-tolerance'; readonly modes: readonly (keyof typeof MODES)[] }> = {
    wallClock: { name: 'wall_ns', unit: 'ns', budget: 'latency', modes: ['timed', 'smoke'] },
    cpuTotal: { name: 'cpu_ns', unit: 'ns', budget: 'latency', modes: ['timed'] },
    mallocCountTotal: { name: 'alloc_count', budget: 'ceiling', modes: ['counted'] },
    mallocBytesCount: { name: 'alloc_bytes', unit: 'bytes', budget: 'ceiling', modes: ['counted'] },
    memoryLeakedBytes: { name: 'live_bytes', unit: 'bytes', budget: 'zero-tolerance', modes: ['counted'] },
    retainCount: { name: 'retain_count', budget: 'ceiling', modes: ['counted'] },
    releaseCount: { name: 'release_count', budget: 'ceiling', modes: ['counted'] },
    retainReleaseDelta: { name: 'retain_release_delta', budget: 'zero-tolerance', modes: ['counted'] },
    instructions: { name: 'instructions', budget: 'instructions', modes: ['instructions'] },
};
const REQUIRED = Record.map(MODES, (_, mode) => Record.values(METRICS).flatMap(({ name, modes }) => (modes.includes(mode) ? [name] : [])));

// --- [MODELS] --------------------------------------------------------------------------

const decodeDisplays = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ SPDisplaysDataType: Schema.NonEmptyArray(Schema.Struct({ sppci_model: Schema.NonEmptyString, sppci_cores: Schema.NonEmptyString })) })));
const decodeExportName = Schema.decodeUnknownEffect(Schema.Struct({ target: Schema.NonEmptyString, name: Schema.NonEmptyString, metric: Schema.NonEmptyString }));
const decodeValues = Schema.decodeUnknownEffect(Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const gpuIdentity = run(['system_profiler', 'SPDisplaysDataType', '-json']).pipe(
    Effect.flatMap(({ stdout }) => decodeDisplays(stdout)),
    Effect.mapBoth({ onSuccess: ({ SPDisplaysDataType: [{ sppci_model, sppci_cores }] }) => `${String.toLowerCase(sppci_model).replaceAll(/[^0-9a-z]+/gv, '-')}-${sppci_cores}-core`, onFailure: NxError.from({ _tag: 'Unavailable' }, 'GPU model and core count') }),
);

const instrumentation = Effect.forEach(['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const, (name) => Config.String(name).pipe(Config.option, Effect.map(Option.filter((v) => v !== '' && v !== '0')), Effect.map(Option.map((v) => `${name}=${v}`)))).pipe(
    Effect.map(Array.getSomes),
);

const decodeExport = Effect.fnUntraced(
    function* (folder: string, file: string) {
        const fs = yield* FileSystem.FileSystem;
        const { target, name, metric } = yield* decodeExportName(EXPORT_NAME.exec(file)?.groups);
        const [header = '', ...lines] = (yield* fs.readFileString(join(folder, file))).split('\n');
        const label = UNIT_LABEL.exec(header)?.groups?.['label'];
        const native = METRICS[metric];
        const unit = native === undefined ? (UNITS[METRIC_SUFFIX.exec(metric)?.groups?.['suffix'] ?? ''] ?? (label === 'ns' ? label : undefined)) : native.unit;
        const unscaled = native?.unit === 'ns' ? label === 'ns' : label === undefined || (label === '#' && unit === undefined) || (label === 'ns' && unit === 'ns');
        yield* unscaled && header.length > 0 ? Effect.void : Effect.fail(new Cause.UnknownError(header, 'Expected an unscaled histogram sample header'));
        const canonical = native?.name ?? metric;
        return {
            target,
            name,
            metric: canonical,
            series: { samples: yield* decodeValues(lines.filter(String.isNonEmpty)), polarity: Suite.inferPolarity(canonical), budget: native?.budget ?? (unit === 'bytes' ? ('ceiling' as const) : ('latency' as const)), sampling: 'sampled' as const, ...(unit !== undefined && { unit }) },
        };
    },
    (effect, folder, file) => Effect.mapError(effect, BenchmarkError.from({ _tag: 'Undecodable', files: [join(folder, file)] }, file)),
);

const decodeRun = Effect.fnUntraced(function* ({ mode, folder, output }: { readonly mode: keyof typeof MODES; readonly folder: string; readonly output: readonly string[] }) {
    const label = basename(folder);
    const failed = Array.findFirstIndex(output, String.startsWith('The following benchmarks failed:')).pipe(
        Option.map((at) => Array.takeWhile(Array.dropWhile(output.slice(at + 1), String.isEmpty), (line) => String.isNonEmpty(line) && !line.startsWith('Writing to '))),
        Option.getOrElse(Array.empty<string>),
        Array.map((line) => `${line.replace(FAILED_ENTRY, (_, target: string, name: string) => `${target}/${name.replaceAll(/[ \/]/gv, '_')}`)}: failed in ${label} run`),
    );
    yield* Array.match([...output.filter((line) => EXPORT_FAILURE.test(line)), ...failed], { onEmpty: () => Effect.void, onNonEmpty: (findings) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'Swift benchmark run was incomplete', findings }, label)) });
    const files = (yield* NxWorkspace.list(folder)).filter((file) => EXPORT_NAME.exec(file)?.groups?.['metric'] !== 'throughput').toSorted();
    return { mode, label, folder, rows: yield* Effect.forEach(files, (file) => decodeExport(folder, file)) };
});

const decodeRuns = Effect.fnUntraced(function* (runs: readonly Effect.Success<ReturnType<typeof decodeRun>>[]) {
    const targets = Record.toEntries(
        Array.groupBy(
            runs.flatMap(({ rows, mode, label }) => rows.map((row) => ({ ...row, mode, label }))),
            Struct.get('target'),
        ),
    );
    const suites = yield* Array.match(targets, {
        onEmpty: () => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: 'histogramSamples exports', searched: runs.map(Struct.get('folder')) }, 'swift benchmark run')),
        onNonEmpty: (grouped) =>
            Effect.forEach(grouped, ([target, entries]) =>
                BenchmarkError.decode(
                    Suite,
                    target,
                )({
                    ecosystem: 'swift',
                    suite: target,
                    benchmarks: Record.collect(Array.groupBy(entries, Struct.get('name')), (name, rows) => {
                        const metrics = Array.groupBy(rows, Struct.get('metric'));
                        const byRound = Array.groupBy(rows, Struct.get('label'));
                        const byMode = Record.map(
                            Array.groupBy(rows, ({ mode }): string => mode),
                            (series) => Array.dedupe(series.map(Struct.get('metric'))),
                        );
                        const faults = [
                            ...runs.flatMap(({ mode, label }) => {
                                const observed = byRound[label] ?? [];
                                const present = new Set(observed.map(Struct.get('metric')));
                                return [
                                    ...Array.union(REQUIRED[mode], byMode[mode] ?? [])
                                        .filter((metric) => !present.has(metric))
                                        .map((metric) => `${metric} missing from ${label} export`),
                                    ...(present.size === observed.length ? [] : [`metric repeated within ${label} export`]),
                                    ...(mode === 'smoke' && observed.some(({ series }) => series.samples.length !== 1) ? [`${label} must record one measured iteration`] : []),
                                ];
                            }),
                            ...Record.collect(metrics, (metric, [first, ...rest]) => [...(rest.some(({ mode }) => mode !== first.mode) ? [`${metric} measured in more than one mode`] : []), ...(rest.some(({ series }) => series.unit !== first.series.unit) ? [`${metric} unit changed between exports`] : [])]).flat(),
                        ];
                        return {
                            name,
                            metrics: Record.map(metrics, (measured) => {
                                const rounds = Array.map(measured, ({ series }) => series.samples);
                                return { ...measured[0].series, samples: Array.flatten(rounds), ...(rounds.length > 1 && { rounds }) };
                            }),
                            ...(faults.length > 0 && { error: faults.join('; ') }),
                        };
                    }),
                }),
            ),
    });
    const findings = suites.flatMap((suite) => suite.erroredEntries().map(({ benchmark, message }) => `${suite.suite}/${benchmark}: ${message}`));
    return Array.isReadonlyArrayNonEmpty(findings) ? yield* BenchmarkError.of({ _tag: 'Refused', detail: 'Swift benchmark run was incomplete', findings }, 'swift benchmark run') : suites;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            packagePath: Schema.NonEmptyString.annotate({ description: 'Swift package directory relative to the workspace root' }),
            mode: executor.defaulted(Schema.Literals(['bench', 'paired', 'smoke', 'stacks', 'executable']), 'bench', 'Count gate, paired timing, one smoke iteration per case, allocation stacks, or a companion executable'),
            target: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Regular expression selecting benchmark targets, each target a complete gated suite' }),
            executable: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Companion executable target run in release mode when mode is executable' }),
            buildCachePath: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Workspace-relative SwiftPM CAS compilation cache directory shared across benchmark builds' }),
            outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root receiving one histogram sample folder per run and measured Suite JSON, a scoped temporary folder without it' }),
            rounds: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 5, 'Timing rounds when running without a baseline directory'),
            baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures'),
            dryRun: executor.dryRun,
            ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01 }),
        }).annotate({ description: 'Measures Swift Release benchmarks in isolated process rounds and gates count and paired timing regressions' }),
        function* ({ packagePath, mode, target, executable, buildCachePath, outputDir, rounds, baseRef, dryRun, __unparsed__: words, ...gating }, { root, project }) {
            const cwd = join(root, packagePath);
            const scratch = resolve(root, SwiftPackage.scratch(yield* SwiftPackage.cacheRoot)(packagePath));
            const buildCache = buildCachePath === undefined ? Array.empty<string>() : (yield* SwiftPackage.buildCache(root))(resolve(root, buildCachePath));
            const fs = yield* FileSystem.FileSystem;
            const gate = (suite: string, host: { readonly gpu?: string | undefined; readonly toolchain?: string | undefined } = {}) =>
                BenchGate.open({ root, project: project.data.root, ecosystem: 'swift', suite, ...host, diagnostic: mode !== 'bench', words, ...(outputDir !== undefined && { artifact: resolve(root, outputDir, `${suite}.json`) }), ...gating });
            const execute = Effect.fnUntraced(function* (argv: readonly [string, ...string[]], environment: string, directory: string) {
                const handle = yield* spawn(argv, { cwd: directory, env: yield* runSanitized.env({ BENCHMARK_MODE: environment }), stdin: 'inherit' });
                const lines = (stream: typeof handle.stdout, echo: (line: string) => Effect.Effect<void>) => stream.pipe(Stream.decodeText, Stream.splitLines, Stream.tap(echo), Stream.runCollect);
                const [output, errors, code] = yield* Effect.all([lines(handle.stdout, Console.log), lines(handle.stderr, Console.error), handle.exitCode], { concurrency: 'unbounded' });
                const refusals = errors.flatMap((line) => Array.fromNullishOr(REFUSAL.exec(line)?.groups?.['reason']));
                yield* Array.match(refusals, {
                    onNonEmpty: (findings) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `${environment} benchmark run refused by its host`, findings }, project.name)),
                    onEmpty: () => (code === 0 ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `swift package benchmark exited ${code} in ${environment} mode` }, project.name))),
                });
                return output;
            }, Effect.scoped);
            const head = { cwd, scratch };
            const invoke = (selected: keyof typeof MODES, exported: readonly string[], at = head) => {
                const { environment, traits, flags } = MODES[selected];
                const traited = SwiftPackage.traited(at.scratch, traits);
                const argv = ['swift', 'package', ...traited.flags, '--disable-sandbox', '--scratch-path', traited.scratch, '--force-resolved-versions', ...buildCache, 'benchmark', ...flags, ...exported, ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]), ...words] as const;
                return dryRun ? Effect.as(Console.log(`would run: BENCHMARK_MODE=${environment} ${CommandLine.display(argv)}`), Option.none<string[]>()) : Effect.asSome(execute(argv, environment, at.cwd));
            };
            const record = (selected: keyof typeof MODES, folder: string, at = head) =>
                invoke(selected, [...EXPORT_FLAGS, '--path', folder], at).pipe(
                    Effect.flatMap((out) =>
                        out.pipe(
                            Option.map((lines) => decodeRun({ mode: selected, folder, output: lines })),
                            Effect.transposeOption,
                        ),
                    ),
                );
            return yield* Match.value(mode).pipe(
                Match.when('executable', () =>
                    Effect.fromNullishOr(executable).pipe(
                        Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: 'executable option when mode is executable' }, packagePath)),
                        Effect.flatMap((companion) => {
                            const argv = ['swift', 'run', '--scratch-path', scratch, '--force-resolved-versions', ...buildCache, '-c', 'release', companion, ...words] as const;
                            return dryRun ? Console.log(`would run: ${CommandLine.display(argv)}`) : Effect.asVoid(runSanitized(argv, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }));
                        }),
                    ),
                ),
                Match.when(Match.is('bench', 'paired'), (measured) =>
                    Effect.gen(function* () {
                        yield* measured === 'paired' && Array.isReadonlyArrayNonEmpty(words) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'paired benchmarking requires a complete suite', findings: words }, project.name)) : Effect.void;
                        const activeInst = yield* instrumentation;
                        yield* Array.isReadonlyArrayNonEmpty(activeInst) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'Metal validation, capture, or HUD variables distort a measured run', findings: activeInst }, project.name)) : Effect.void;
                        const gpu = !dryRun && project.data.metadata?.['host'] === 'metal' ? yield* gpuIdentity : undefined;
                        const toolchain = dryRun ? undefined : yield* runSanitized(['swift', '--version'], { cwd }).pipe(Effect.flatMap(({ stdout }) => Effect.fromOption(Iterable.head(String.linesIterator(stdout.trim())), () => NxError.of({ _tag: 'Unavailable' }, 'Swift compiler version'))));
                        const host = { gpu, toolchain };
                        const opened = yield* gate(project.name, host);
                        const folder = outputDir === undefined ? yield* fs.makeTempDirectoryScoped() : resolve(root, outputDir, 'samples');
                        yield* dryRun ? Effect.void : fs.remove(folder, { recursive: true, force: true });
                        return yield* Match.value({ measured, dryRun }).pipe(
                            Match.when({ measured: 'paired', dryRun: true }, () => Console.log(`would compare Swift timing at HEAD and its merge base with ${baseRef}`)),
                            Match.when({ measured: 'paired' }, () =>
                                Effect.gen(function* () {
                                    const { sha, tree } = yield* BenchGate.base({ root, ref: baseRef });
                                    const base = { cwd: join(tree, packagePath), scratch: join(tree, '.cache', packagePath, basename(scratch)) };
                                    const seen = { base: new Map<number, readonly string[]>(), head: new Map<number, readonly string[]>() };
                                    const capture = (side: 'base' | 'head', index: number, at: typeof head) =>
                                        record('timed', join(folder, `${side}-${index + 1}`), at).pipe(
                                            Effect.flatMap((recorded) => recorded.pipe(Option.toArray, decodeRuns)),
                                            Effect.flatMap((suites) => {
                                                const names = suites.map(Struct.get('suite'));
                                                seen[side].set(index, names);
                                                const other = seen[side === 'head' ? 'base' : 'head'].get(index) ?? names;
                                                const [baseNames, headNames] = side === 'base' ? [names, other] : [other, names];
                                                const findings = [...Array.difference(baseNames, headNames).map((s) => `target disappeared from the candidate run: ${s}`), ...Array.difference(headNames, baseNames).map((s) => `target missing from the merge base: ${s}`)];
                                                const sole = suites.length === 1 ? suites[0] : undefined;
                                                return Array.isReadonlyArrayNonEmpty(findings)
                                                    ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'Swift timing targets differ', findings }, project.name))
                                                    : Effect.succeed(sole ?? new Suite({ ecosystem: 'swift', suite: project.name, benchmarks: suites.flatMap((s) => s.benchmarks.map((e) => ({ ...e, name: `${s.suite}/${e.name}` }))) }));
                                            }),
                                        );
                                    const { base: mergedBase, head: mergedHead } = yield* BenchGate.paired({ base: (i) => capture('base', i, base), head: (i) => capture('head', i, head), required: (round) => opened.required(round, 'paired'), baseCommit: sha });
                                    const suiteNames = Array.dedupe(seen.head.get(0) ?? []);
                                    const split = (merged: Suite, name: string) => new Suite({ ...merged, suite: name, benchmarks: merged.benchmarks.flatMap((e) => (e.name.startsWith(`${name}/`) ? [{ ...e, name: e.name.slice(name.length + 1) }] : [])) });
                                    yield* Effect.validate(
                                        suiteNames.length <= 1 ? [mergedHead.suite] : suiteNames,
                                        (name) => Effect.flatMap(name === project.name ? Effect.succeed(opened) : gate(name, host), (c) => c.compare(suiteNames.length <= 1 ? mergedBase : split(mergedBase, name), suiteNames.length <= 1 ? mergedHead : split(mergedHead, name))),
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
                                    const stored = Option.isSome(BenchGate.layout(project.data.root));
                                    const previews = stored && Array.isReadonlyArrayNonEmpty(first) ? yield* decodeRuns(first) : [];
                                    const rest = stored
                                        ? yield* Effect.forEach(Array.makeBy(Array.max([1, ...previews.map((s) => opened.required(s, 'stored'))], Number.Order), Function.identity).slice(1), counts)
                                        : [Array.getSomes(yield* Effect.forEach(Array.makeBy(rounds, Number.increment), (round) => record('timed', join(folder, `timed-${round}`))))];
                                    const runs = [...first, ...rest.flat()];
                                    yield* Array.isReadonlyArrayNonEmpty(runs) ? decodeRuns(runs).pipe(Effect.flatMap((suites) => Effect.validate(suites, (s) => Effect.flatMap(s.suite === project.name ? Effect.succeed(opened) : gate(s.suite, host), (c) => c.check(s)), { discard: true }))) : Effect.void;
                                }),
                            ),
                        );
                    }).pipe(Effect.scoped),
                ),
                Match.when('smoke', () =>
                    Effect.gen(function* () {
                        yield* gate(project.name);
                        const smoked = Option.toArray(yield* record('smoke', yield* fs.makeTempDirectoryScoped()));
                        yield* Array.isReadonlyArrayNonEmpty(smoked) ? decodeRuns(smoked) : Effect.void;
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
