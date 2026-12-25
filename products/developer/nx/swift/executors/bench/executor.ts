import { basename, join, resolve } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import type { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { Array, Cause, Config, Console, Effect, FileSystem, Function, Iterable, Match, Option, Record, Result, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import { runSanitized } from '#/run-sanitized';
import { SwiftPackage } from '#/swift-package';
import { Xcconfig } from '#/xcconfig';

// --- [VALUES] --------------------------------------------------------------------------

const MODES = {
    instructions: { environment: 'instructions', traits: [], flags: [] },
    counted: { environment: 'counted', traits: ['AllocationCounting'], flags: [] },
    timed: { environment: 'timed', traits: [], flags: [] },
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
    wallClock: { name: 'wall_ns', unit: 'ns', budget: 'latency', modes: ['timed'] },
    cpuTotal: { name: 'cpu_ns', unit: 'ns', budget: 'latency', modes: ['timed'] },
    mallocCountTotal: { name: 'alloc_count', budget: 'ceiling', modes: ['counted'] },
    mallocBytesCount: { name: 'alloc_bytes', unit: 'bytes', budget: 'ceiling', modes: ['counted'] },
    memoryLeakedBytes: { name: 'live_bytes', unit: 'bytes', budget: 'zero-tolerance', modes: ['counted'] },
    retainCount: { name: 'retain_count', budget: 'ceiling', modes: ['counted'] },
    releaseCount: { name: 'release_count', budget: 'ceiling', modes: ['counted'] },
    retainReleaseDelta: { name: 'retain_release_delta', budget: 'zero-tolerance', modes: ['counted'] },
    instructions: { name: 'instructions', budget: 'instructions', modes: ['instructions'] },
};
const NATIVE = Record.map(MODES, (_, mode) => Record.values(METRICS).flatMap(({ name, modes }) => (modes.includes(mode) ? [name] : [])));

// --- [TYPES] ---------------------------------------------------------------------------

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
        return { target, name, metric: canonical, series: { samples: yield* decodeValues(lines.filter(String.isNonEmpty)), budget: native?.budget ?? (unit === 'bytes' ? ('ceiling' as const) : ('latency' as const)), ...(unit !== undefined && { unit }) } };
    },
    (effect, folder, file) => Effect.mapError(effect, BenchmarkError.from({ _tag: 'Undecodable' }, join(folder, file))),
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
    return { mode, label, folder, rows: yield* Effect.forEach(files, (file) => decodeExport(folder, file), { concurrency: 'unbounded' }) };
});

const joined = (runs: readonly Effect.Success<ReturnType<typeof decodeRun>>[], suite: string): Effect.Effect<(typeof Suite.Measurement)['Encoded'], BenchmarkError> => {
    const rows = runs.flatMap((held) => held.rows.map((row) => ({ ...row, ...Struct.pick(held, ['mode', 'label']), name: row.target === suite ? row.name : `${row.target}/${row.name}` })));
    const measured = Record.map(Array.groupBy(rows, Struct.get('name')), (entries) => Array.groupBy(entries, Struct.get('metric')));
    return Array.match(rows, {
        onEmpty: () => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: 'histogramSamples exports', searched: runs.map(Struct.get('folder')) }, suite)),
        onNonEmpty: () =>
            Effect.succeed({
                benchmarks: Record.collect(measured, (name, metrics) => {
                    const faults = [
                        ...runs.flatMap(({ mode, label }) => {
                            const [absent, held] = Array.partition(NATIVE[mode], (metric) => ((metrics[metric] ?? []).some((row) => row.label === label) ? Result.succeed(metric) : Result.fail(metric)));
                            return held.length === 0 ? [] : absent.map((metric) => `${metric} missing from ${label} export`);
                        }),
                        ...Record.collect(metrics, (metric, [first, ...rest]) => [...(rest.some(({ mode }) => mode !== first.mode) ? [`${metric} measured in more than one mode`] : []), ...(rest.some(({ label }) => label === first.label) ? [`${metric} repeated within ${first.label} export`] : [])]).flat(),
                    ];
                    return { name, metrics: Record.map(metrics, ([{ series }]) => series), ...(faults.length > 0 && { error: faults.join('; ') }) };
                }),
            }),
    });
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = benchmarkExecutor(
    {
        description: 'Measures Swift Release benchmarks in interleaved merge-base and head rounds of instruction, allocation, and timing phases and compares the two sides with @rasm/benchmark statistics',
        options: {
            packagePath: Schema.NonEmptyString.annotate({ description: 'Swift package directory relative to the workspace root' }),
            mode: executor.defaulted(Schema.Literals(['bench', 'stacks', 'executable']), 'bench', 'Merge-base comparison, allocation stacks, or a companion executable'),
            target: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Regular expression selecting benchmark targets' }),
            executable: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Companion executable target run in release mode when mode is executable' }),
        },
        thresholds: { alpha: 0.01, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, allocTolerance: 0.01 },
    },
    function* ({ packagePath, mode, target, executable, __unparsed__: words }, { root, project, nxJsonConfiguration }) {
        const cwd = join(root, packagePath);
        const scratch = resolve(root, SwiftPackage.scratch(NxWorkspace.cacheRoot(root, nxJsonConfiguration), packagePath));
        const execute = Effect.fnUntraced(function* (argv: readonly [string, ...string[]], directory: string, environment: Record.ReadonlyRecord<string, string> & { readonly BENCHMARK_MODE: string }) {
            const handle = yield* spawn(argv, { cwd: directory, env: yield* runSanitized.env(environment), stdin: 'inherit' });
            const lines = (stream: typeof handle.stdout, echo: (line: string) => Effect.Effect<void>) => stream.pipe(Stream.decodeText, Stream.splitLines, Stream.tap(echo), Stream.runCollect);
            const [output, errors, code] = yield* Effect.all([lines(handle.stdout, Console.log), lines(handle.stderr, Console.error), handle.exitCode], { concurrency: 'unbounded' });
            const refusals = errors.flatMap((line) => Array.fromNullishOr(REFUSAL.exec(line)?.groups?.['reason']));
            yield* Array.match(refusals, {
                onNonEmpty: (findings) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `${environment.BENCHMARK_MODE} benchmark run refused by its host`, findings }, project.name)),
                onEmpty: () => (code === 0 ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `swift package benchmark exited ${code} in ${environment.BENCHMARK_MODE} mode` }, project.name))),
            });
            return output;
        }, Effect.scoped);
        const released = yield* Config.String('XCODE_XCCONFIG_FILE').pipe(
            Config.option,
            Effect.map(Option.toArray),
            Effect.flatMap(Effect.forEach((at) => Xcconfig.read(root, resolve(root, at)))),
            Effect.map((files) => Xcconfig.evaluate(files.flatMap(Struct.get('assignments')), { conditions: { config: 'Release' }, unstated: Function.constUndefined }).setting('SWIFT_OPTIMIZATION_LEVEL')),
        );
        const compilation = Option.toArray(released).flatMap((level) => ['-Xswiftc', level]);
        const invoke = (selected: keyof typeof MODES, exported: readonly string[], at: { readonly cwd: string; readonly scratch: string; readonly environment: Record.ReadonlyRecord<string, string> }) => {
            const { environment, traits, flags } = MODES[selected];
            const argv = [
                'swift',
                'package',
                ...(traits.length === 0 ? [] : ['--traits', traits.join(',')]),
                '--disable-sandbox',
                '--scratch-path',
                [at.scratch, ...traits].join('-'),
                '--force-resolved-versions',
                SwiftPackage.caching,
                ...compilation,
                'benchmark',
                ...flags,
                ...exported,
                ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]),
                ...words,
            ] as const;
            return execute(argv, at.cwd, { ...at.environment, BENCHMARK_MODE: environment });
        };
        const host = yield* Match.value(mode).pipe(
            Match.when('executable', () =>
                Effect.fromNullishOr(executable).pipe(
                    Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: 'executable option when mode is executable' }, packagePath)),
                    Effect.flatMap((companion) => runSanitized(['swift', 'run', '--scratch-path', scratch, '--force-resolved-versions', SwiftPackage.caching, ...compilation, '-c', 'release', companion, ...words], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })),
                    Effect.as(undefined),
                ),
            ),
            Match.when('stacks', () => Effect.as(invoke('stacks', [], { cwd, scratch, environment: {} }), undefined)),
            Match.when('bench', () =>
                Effect.gen(function* () {
                    const distorting = yield* instrumentation;
                    yield* Array.isReadonlyArrayNonEmpty(distorting) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'Metal validation, capture, or HUD variables distort a measured run', findings: distorting }, project.name)) : Effect.void;
                    const gpu = project.data.metadata?.['host'] === 'metal' ? { gpu: yield* gpuIdentity } : {};
                    const toolchain = yield* runSanitized(['swift', '--version'], { cwd }).pipe(Effect.flatMap(({ stdout }) => Effect.fromOption(Iterable.head(String.linesIterator(stdout.trim())), () => NxError.of({ _tag: 'Unavailable' }, 'Swift compiler version'))));
                    return { ...gpu, toolchain };
                }),
            ),
            Match.exhaustive,
        );
        return host === undefined
            ? undefined
            : {
                  ecosystem: 'swift',
                  host,
                  prepare: ({ root: tree, environment }) => Effect.succeed({ cwd: join(tree, packagePath), scratch: tree === root ? scratch : join(tree, '.cache', packagePath, basename(scratch)), environment }),
                  measure: (side, { suite, folder }) =>
                      Effect.forEach(['instructions', 'counted', 'timed'] as const, (phase) => {
                          const exported = `${folder}-${phase}`;
                          return invoke(phase, [...EXPORT_FLAGS, '--path', exported], side).pipe(Effect.flatMap((output) => decodeRun({ mode: phase, folder: exported, output })));
                      }).pipe(Effect.flatMap((runs) => joined(runs, suite))),
              };
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
