import { basename, dirname, join, resolve } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import type { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Config, Console, Effect, FileSystem, Filter, Function, Option, Record, Schema, SchemaTransformation, String, Struct } from 'effect';
import { runDeveloperTool } from '#/run-developer-tool';
import { SwiftPackage } from '#/swift-package';
import { Xcconfig } from '#/xcconfig';

// --- [VALUES] --------------------------------------------------------------------------

const PHASES = {
    instructions: { benchmarkMode: 'instructions', traits: [], flags: [] },
    counted: { benchmarkMode: 'counted', traits: ['AllocationCounting'], flags: [] },
    timed: { benchmarkMode: 'timed', traits: [], flags: [] },
    stacks: { benchmarkMode: 'counted', traits: ['AllocationCounting'], flags: ['--allocation-stacks'] },
} as const satisfies Record<string, { readonly benchmarkMode: string; readonly traits: readonly string[]; readonly flags: readonly string[] }>;
const REFUSAL = /^refused: (?<reason>.+)$/v;
const EXPORT_FLAGS = ['--format', 'histogramSamples', '--time-units', 'nanoseconds', '--no-progress', '--quiet'] as const;
const EXPORT_NAME = /^[^.]+\.(?<target>[^.]+)\.(?<name>.+)\.(?<metric>[^.]+)\.histogram\.samples\.tsv$/v;
const UNIT_LABEL = / \((?<label>[^\(\)]+)\)$/v;
const METRIC_SUFFIX = /(?<!_per)_(?<suffix>[a-z]+)$/v;
const FAILED_ENTRY = /^(?<target>[^\/]+)\/(?<name>.+)$/v;
const EXPORT_FAILURE = /^(?:Failed to (?:close fd for|open file|write to file)|Lacking permissions to write to) /v;
const UNITS: Record.ReadonlyRecord<string, 'ns' | 'bytes'> = { ns: 'ns', bytes: 'bytes' };
const METRICS: Record.ReadonlyRecord<string, { readonly name: string; readonly unit?: 'ns' | 'bytes'; readonly budget: 'latency' | 'ceiling' | 'instructions' | 'zero-tolerance'; readonly phase: keyof typeof PHASES }> = {
    wallClock: { name: 'wall_ns', unit: 'ns', budget: 'latency', phase: 'timed' },
    cpuTotal: { name: 'cpu_ns', unit: 'ns', budget: 'latency', phase: 'timed' },
    mallocCountTotal: { name: 'alloc_count', budget: 'ceiling', phase: 'counted' },
    mallocBytesCount: { name: 'alloc_bytes', unit: 'bytes', budget: 'ceiling', phase: 'counted' },
    memoryLeakedBytes: { name: 'live_bytes', unit: 'bytes', budget: 'zero-tolerance', phase: 'counted' },
    retainCount: { name: 'retain_count', budget: 'ceiling', phase: 'counted' },
    releaseCount: { name: 'release_count', budget: 'ceiling', phase: 'counted' },
    retainReleaseDelta: { name: 'retain_release_delta', budget: 'zero-tolerance', phase: 'counted' },
    instructions: { name: 'instructions', budget: 'instructions', phase: 'instructions' },
};
const BUILT_IN_METRICS = Record.map(PHASES, (_, phase) => Record.values(METRICS).flatMap((metric) => (metric.phase === phase ? [metric.name] : [])));

// --- [TYPES] ---------------------------------------------------------------------------

const decodeDisplays = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ SPDisplaysDataType: Schema.NonEmptyArray(Schema.Struct({ sppci_model: Schema.NonEmptyString, sppci_cores: Schema.NonEmptyString })) })));
const decodeExportName = Schema.decodeUnknownEffect(Schema.Struct({ target: Schema.NonEmptyString, name: Schema.NonEmptyString, metric: Schema.NonEmptyString }));
const decodeValues = Schema.decodeUnknownEffect(Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const gpuIdentity = runProcess(['system_profiler', 'SPDisplaysDataType', '-json']).pipe(
    Effect.flatMap(({ stdout }) => decodeDisplays(stdout)),
    Effect.mapBoth({ onSuccess: ({ SPDisplaysDataType: [{ sppci_model, sppci_cores }] }) => `${String.toLowerCase(sppci_model).replaceAll(/[^0-9a-z]+/gv, '-')}-${sppci_cores}-core`, onFailure: NxError.from({ _tag: 'Unavailable' }, 'GPU model and core count') }),
);

const decodeExport = Effect.fnUntraced(
    function* (folder: string, file: string) {
        const fs = yield* FileSystem.FileSystem;
        const { target, name, metric } = yield* decodeExportName(EXPORT_NAME.exec(file)?.groups);
        const [header = '', ...lines] = (yield* fs.readFileString(join(folder, file))).split('\n');
        const label = UNIT_LABEL.exec(header)?.groups?.['label'];
        const native = METRICS[metric];
        const unit = native === undefined ? (UNITS[METRIC_SUFFIX.exec(metric)?.groups?.['suffix'] ?? ''] ?? (label === 'ns' ? label : undefined)) : native.unit;
        const isUnscaled = native?.unit === 'ns' ? label === 'ns' : label === undefined || (label === '#' && unit === undefined) || (label === 'ns' && unit === 'ns');
        yield* isUnscaled && header.length > 0 ? Effect.void : Effect.fail(new Cause.UnknownError(header, 'Expected an unscaled histogram sample header'));
        const canonical = native?.name ?? metric;
        return { target, name, metric: canonical, series: { samples: yield* decodeValues(lines.filter(String.isNonEmpty)), budget: native?.budget ?? (unit === 'bytes' ? ('ceiling' as const) : ('latency' as const)), ...(unit !== undefined && { unit }) } };
    },
    (effect, folder, file) => Effect.mapError(effect, BenchmarkError.from({ _tag: 'Undecodable' }, join(folder, file))),
);

const decodePhase = Effect.fnUntraced(function* ({ phase, folder, output }: { readonly phase: keyof typeof PHASES; readonly folder: string; readonly output: readonly string[] }) {
    const label = `${basename(dirname(folder))}-${phase}`;
    const failures = Array.findFirstIndex(output, String.startsWith('The following benchmarks failed:')).pipe(
        Option.map((headingIndex) => Array.takeWhile(Array.dropWhile(output.slice(headingIndex + 1), String.isEmpty), (line) => String.isNonEmpty(line) && !line.startsWith('Writing to '))),
        Option.getOrElse(Array.empty<string>),
        Array.map((line) => `${line.replace(FAILED_ENTRY, (_, target: string, name: string) => `${target}/${name.replaceAll(/[ \/]/gv, '_')}`)}: failed in ${label} run`),
    );
    const findings = [...output.filter((line) => EXPORT_FAILURE.test(line)), ...failures];
    yield* findings.length === 0 ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: 'Swift benchmark run was incomplete', findings }, label);
    const files = (yield* NxWorkspace.listOptional(folder)).filter((file) => EXPORT_NAME.exec(file)?.groups?.['metric'] !== 'throughput').toSorted();
    return yield* Effect.forEach(files, (file) => Effect.map(decodeExport(folder, file), (row) => ({ ...row, phase })), { concurrency: 'unbounded' });
});

const joinPhases = (rows: readonly Effect.Success<ReturnType<typeof decodePhase>>[number][], phases: readonly (keyof typeof PHASES)[], suite: string): (typeof Suite.Measurement)['Encoded'] => {
    const cases = Record.map(
        Array.groupBy(rows, ({ target, name }) => (target === suite ? name : `${target}/${name}`)),
        Array.groupBy(Struct.get('metric')),
    );
    return {
        benchmarks: Record.collect(cases, (name, metrics) => {
            const missing = phases.flatMap((phase) => {
                const [present, absent] = Array.partition(
                    BUILT_IN_METRICS[phase],
                    Filter.fromPredicate((metric) => (metrics[metric] ?? []).some((row) => row.phase === phase)),
                );
                return present.length === 0 ? [] : absent.map((metric) => `${metric} missing from ${phase} export`);
            });
            const duplicates = Record.collect(metrics, (metric, exportedRows) => (exportedRows.length > 1 ? [`${metric} exported more than once, by ${exportedRows.map(Struct.get('phase')).join(', ')}`] : [])).flat();
            const faults = [...missing, ...duplicates];
            return { name, metrics: Record.map(metrics, ([{ series }]) => series), ...(faults.length > 0 && { error: faults.join('; ') }) };
        }),
    };
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const benchExecutor = benchmarkExecutor(
    {
        description: 'Measures Swift Release benchmarks in interleaved merge-base and head rounds of instruction, allocation, and timing phases and compares the two sides with @rasm/benchmark statistics',
        options: {
            packagePath: Schema.NonEmptyString.annotate({ description: 'Swift package directory relative to the workspace root' }),
            dynamicManifest: executor.withDefault(Schema.Boolean, false, 'The package or a local dependency reads files or environment variables in its manifest'),
            mode: executor.withDefault(Schema.Literals(['bench', 'stacks', 'executable']), 'bench', 'Merge-base comparison, allocation stacks, or a companion executable'),
            target: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Regular expression selecting benchmark targets' }),
            executable: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Companion executable target run in release mode when mode is executable' }),
        },
        thresholds: { alpha: 0.01, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, allocTolerance: 0.01 },
    },
    Effect.fnUntraced(function* ({ packagePath, dynamicManifest, mode, target, executable, __unparsed__: words }, { root, project, nxJsonConfiguration }) {
        const optimizationLevel = yield* Config.String('XCODE_XCCONFIG_FILE').pipe(
            Config.option,
            Effect.map(Option.toArray),
            Effect.flatMap(Effect.forEach((file) => Xcconfig.read(root, resolve(root, file)))),
            Effect.map((files) => Xcconfig.evaluate(files.flatMap(Struct.get('assignments')), { conditions: { config: 'Release' }, unstated: Function.constUndefined }).setting('SWIFT_OPTIMIZATION_LEVEL')),
        );
        const compilation = Option.toArray(optimizationLevel).flatMap((level) => ['-Xswiftc', level]);
        const checkout = Effect.fnUntraced(function* ({ root: tree, environment }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }) {
            const cwd = join(tree, packagePath);
            const scratch = resolve(tree, SwiftPackage.scratchPath(tree === root ? NxWorkspace.cacheRoot(root, nxJsonConfiguration) : '.cache', packagePath));
            const { toolchain, args } = yield* SwiftPackage.readDeployment({ cwd, scratch, environment, dynamicManifest });
            return { cwd, environment, toolchain, build: (traits: readonly string[] = []) => ['--scratch-path', [scratch, ...traits].join('-'), '--force-resolved-versions', ...SwiftPackage.buildCaching(dynamicManifest), ...compilation, ...args] };
        });
        const invoke = Effect.fnUntraced(function* (phase: keyof typeof PHASES, exportArguments: readonly string[], side: Effect.Success<ReturnType<typeof checkout>>) {
            const { benchmarkMode, traits, flags } = PHASES[phase];
            const argv = ['swift', 'package', ...(traits.length === 0 ? [] : ['--traits', traits.join(',')]), '--disable-sandbox', ...side.build(traits), 'benchmark', ...flags, ...exportArguments, ...Array.fromNullishOr(target).flatMap((pattern) => ['--target', pattern]), ...words] as const;
            const echo = (line: string, from: 'stdout' | 'stderr') => (from === 'stdout' ? Console.log(line) : Console.error(line));
            const result = yield* runDeveloperTool(argv, { cwd: side.cwd, env: { ...side.environment, BENCHMARK_MODE: benchmarkMode }, stdin: 'inherit', accepts: Function.constTrue, onLine: echo });
            const refusals = result.lines.flatMap((line) => Array.fromNullishOr(REFUSAL.exec(line)?.groups?.['reason']));
            yield* refusals.length === 0 ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: `${phase} benchmark run refused by its host`, findings: refusals }, project.name);
            return yield* result.hasExitCode(0) ? Effect.succeed(result.lines) : result.toError();
        });
        const comparison = Effect.gen(function* () {
            const gpu = project.data.metadata?.['host'] === 'metal' ? { gpu: yield* gpuIdentity } : {};
            const phases = ['instructions', 'counted', 'timed'] as const;
            return {
                ecosystem: 'swift',
                host: gpu,
                prepare: Effect.fnUntraced(function* (tree: Parameters<typeof checkout>[0], suite: string) {
                    const side = yield* checkout(tree);
                    return ({ folder }: { readonly folder: string }) =>
                        Effect.forEach(phases, (phase) => Effect.flatMap(invoke(phase, [...EXPORT_FLAGS, '--path', join(folder, phase)], side), (output) => decodePhase({ phase, folder: join(folder, phase), output }))).pipe(
                            Effect.map(Array.flatten),
                            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => BenchmarkError.of({ _tag: 'Missing', expected: 'histogramSamples exports', searched: phases.map((phase) => join(folder, phase)) }, suite)),
                            Effect.map((rows) => ({ ...joinPhases(rows, phases, suite), host: { toolchain: side.toolchain } })),
                        );
                }),
            };
        });
        const head = checkout({ root, environment: {} });
        const companion = Effect.gen(function* () {
            const name = yield* Effect.fromNullishOr(executable).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: 'executable option when mode is executable' }, packagePath)));
            const { cwd, build } = yield* head;
            return yield* runDeveloperTool(['swift', 'run', ...build(), '-c', 'release', name, ...words], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
        });
        return yield* {
            bench: comparison,
            stacks: head.pipe(
                Effect.flatMap((side) => invoke('stacks', [], side)),
                Effect.as(undefined),
            ),
            executable: Effect.as(companion, undefined),
        }[mode];
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchExecutor };
