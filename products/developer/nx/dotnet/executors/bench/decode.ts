import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Predicate, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GENERATIONS = ['Gen0Collections', 'Gen1Collections', 'Gen2Collections'] as const;
const MEMORY_METRICS = new Set(['Allocated Memory', ...GENERATIONS.map((_, index) => `Gen${index}Collects`)]);
const METRIC_NAMES = new Map([
    ['CompletedWorkItemCount', 'work_items'],
    ['LockContentionCount', 'lock_contentions'],
    ['ExceptionFrequency', 'exceptions'],
]);
const ITERATION_UNIT = /(?<unit>(?<=_)(?:ns|bytes)|^cycles)$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(
    Schema.Struct({
        HostEnvironmentInfo: Schema.Struct({
            HasAttachedDebugger: Schema.Boolean,
            Configuration: Schema.String,
            ...Struct.Record(['ProcessorName', 'BenchmarkDotNetVersion', 'RuntimeVersion', 'DotNetCliVersion'], Schema.NullOr(Schema.String).pipe(Schema.optionalKey)),
            PhysicalCoreCount: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.NullOr, Schema.optionalKey),
        }),
        Benchmarks: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['DisplayInfo', 'FullName'], Schema.NonEmptyString),
                Statistics: Schema.NullOr(Schema.Record(Schema.String, Schema.Unknown)),
                Measurements: Schema.Array(
                    Schema.Struct({
                        ...Struct.Record(['IterationMode', 'IterationStage'], Schema.String),
                        ...Struct.Record(['LaunchIndex', 'IterationIndex', 'Operations'], Schema.Int),
                        Nanoseconds: Schema.Finite,
                    }),
                ),
                Memory: Schema.Struct({
                    ...Struct.Record(GENERATIONS, Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))),
                    TotalOperations: Schema.Int.check(Schema.isGreaterThan(0)),
                    BytesAllocatedPerOperation: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.NullOr),
                }).pipe(Schema.NullOr, Schema.optionalKey),
                Metrics: Schema.Struct({ Value: Schema.Finite, Descriptor: Schema.Struct({ Id: Schema.NonEmptyString, Unit: Schema.NonEmptyString, TheGreaterTheBetter: Schema.Boolean }) }).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
            }),
        ),
    }),
);

const Companion = Schema.fromJsonString(
    Schema.Record(
        Schema.NonEmptyString,
        Schema.Struct({
            series: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyArray(Schema.Finite)),
            host: Schema.Struct({ p_core_ratio: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) }),
            error: Schema.optionalKey(Schema.NonEmptyString),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBdnFullJson = (
    reports: readonly { readonly file: string; readonly text: string; readonly framework?: string; readonly companions?: readonly { readonly file: string; readonly text: string }[] }[],
    options: { readonly ecosystem: string; readonly suiteName: string; readonly includeJob?: boolean },
): Effect.Effect<Suite, NxError> =>
    Effect.forEach(
        reports,
        Effect.fnUntraced(function* ({ file, text, framework, companions = [] }) {
            const { HostEnvironmentInfo: host, Benchmarks } = yield* NxWorkspace.decode(Report, file)(text);
            yield* !host.HasAttachedDebugger && host.Configuration === 'RELEASE' ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet requires an optimized assembly run without an attached debugger' }, file));
            const readings = (yield* Effect.forEach(companions, (companion) => NxWorkspace.decode(Companion, companion.file)(companion.text))).flatMap(Record.toEntries);
            const byCase = Map.groupBy(readings, ([name]) => name);
            const names = new Set(Benchmarks.map(Struct.get('FullName')));
            const unmatched = byCase
                .keys()
                .filter((name) => !names.has(name))
                .toArray();
            yield* Array.isArrayNonEmpty(unmatched) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Iteration files have no corresponding benchmark in the Full JSON report', findings: unmatched }, file)) : Effect.void;
            yield* byCase.size === 0 || names.size === Benchmarks.length ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Iteration files cannot distinguish multiple jobs with the same benchmark name' }, file));
            const benchmarks = yield* Effect.forEach(
                Benchmarks,
                Effect.fnUntraced(function* ({ FullName, DisplayInfo, Statistics, Measurements, Memory, Metrics }) {
                    const name = [framework, options.includeJob === true ? DisplayInfo : FullName].filter(Predicate.isNotUndefined).join(' :: ');
                    const rows = Measurements.filter(({ IterationMode, IterationStage }) => IterationMode === 'Workload' && IterationStage === 'Actual');
                    const taken = (byCase.get(FullName) ?? []).map(([, sample]) => sample);
                    const series = taken.flatMap((entry) => Record.toEntries(entry.series));
                    const invalid = Map.groupBy(rows, Struct.get('LaunchIndex'))
                        .values()
                        .some((launch) => new Set(launch.map(Struct.get('IterationIndex'))).size !== launch.length || launch.some(({ Operations, Nanoseconds }) => Operations <= 0 || Nanoseconds < 0));
                    const findings = [
                        ...taken.flatMap(({ error }) => Array.fromNullishOr(error)),
                        ...series.flatMap(([metric, samples]) => (samples.length === rows.length ? [] : [`${metric}: got ${samples.length}, expected ${rows.length} actual workload samples`])),
                        ...(invalid ? ['Actual workload measurements contain duplicate indices or invalid operations or nanoseconds'] : []),
                    ];
                    yield* findings.length === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: `${name}: ${findings.join('. ')}` }, file));
                    const wall = rows.map(({ Nanoseconds, Operations }) => Nanoseconds / Operations);
                    const rounds = (samples: Array.NonEmptyReadonlyArray<number>) => {
                        const launches = Map.groupBy(Array.zip(rows, samples), ([{ LaunchIndex }]) => LaunchIndex)
                            .values()
                            .filter(Array.isArrayNonEmpty)
                            .map((launch) => Array.map(launch, ([, value]) => value))
                            .toArray();
                        return Array.isArrayNonEmpty(launches) ? { samples: Array.flatten(launches), rounds: launches } : { samples };
                    };
                    const memory = Predicate.isNotNullish(Memory)
                        ? [
                              ...Array.fromNullishOr(Memory.BytesAllocatedPerOperation).map((value) => ['alloc_bytes', { samples: Array.make(value), unit: 'bytes', budget: 'ceiling', sampling: 'sampled' }] as const),
                              ...GENERATIONS.map((key, index) => [`gen${index}_collections`, { samples: Array.make(Memory[key] / Memory.TotalOperations), budget: 'ceiling', sampling: 'sampled' }] as const),
                          ]
                        : [];
                    const metrics = (Metrics ?? []).flatMap(({ Value, Descriptor: { Id, Unit, TheGreaterTheBetter } }) =>
                        MEMORY_METRICS.has(Id) ? [] : [[METRIC_NAMES.get(Id) ?? Id, { samples: Array.make(Value), ...(Unit !== 'Count' && { unit: Unit }), polarity: TheGreaterTheBetter ? 'higher' : 'lower', budget: Id === 'ExceptionFrequency' ? 'zero-tolerance' : 'ceiling', sampling: 'sampled' }] as const],
                    );
                    const entries = [
                        ...memory,
                        ...metrics,
                        ...series.map(([metric, samples]) => {
                            const unit = ITERATION_UNIT.exec(metric)?.groups?.['unit'];
                            return [metric, { ...rounds(samples), ...(unit !== undefined && { unit }), budget: metric === 'instructions' ? 'instructions' : 'latency', sampling: 'sampled' }] as const;
                        }),
                    ];
                    const repeated = Map.groupBy(entries, ([metric]) => metric)
                        .entries()
                        .filter(([metric, same]) => same.length > 1 || metric === 'wall_ns')
                        .map(([metric]) => metric)
                        .toArray();
                    yield* repeated.length === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: `${name}: BenchmarkDotNet metric ids repeat: ${repeated.join(', ')}` }, file));
                    return Array.isArrayNonEmpty(wall) && Statistics !== null ? { name, metrics: { wall_ns: { ...rounds(wall), unit: 'ns' }, ...Record.fromEntries(entries) } } : { name, metrics: {}, error: 'BenchmarkDotNet produced no successful Actual Workload measurements' };
                }),
            );
            return {
                host,
                benchmarks,
                shares: readings.flatMap(([, reading]) => Array.fromNullishOr(reading.host.p_core_ratio)),
            };
        }),
    ).pipe(
        Effect.flatMap((decoded) => {
            const host = decoded[0]?.host;
            const versions = [host?.RuntimeVersion, host?.BenchmarkDotNetVersion, host?.DotNetCliVersion];
            const shares = decoded.flatMap(Struct.get('shares'));
            return NxWorkspace.decode(
                Suite,
                options.suiteName,
            )({
                ecosystem: options.ecosystem,
                suite: options.suiteName,
                host: {
                    platform,
                    arch,
                    ...(Predicate.isNotNullish(host?.ProcessorName) && { cpuModel: host.ProcessorName }),
                    ...(Predicate.isNotNullish(host?.PhysicalCoreCount) && { cpuCores: host.PhysicalCoreCount }),
                    ...(versions.every(Predicate.isNotNullish) && { toolchain: versions.join(' / ') }),
                    ...(Array.isArrayNonEmpty(shares) && { pCoreRatio: Number.ReducerMin.combineAll(shares) }),
                },
                benchmarks: decoded.flatMap(Struct.get('benchmarks')),
            });
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBdnFullJson };
