import { BenchmarkError } from '@rasm/benchmark/errors';
import type { Suite } from '@rasm/benchmark/suite';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Equal, Number, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const GENERATIONS = ['Gen0Collections', 'Gen1Collections', 'Gen2Collections'] as const;
const MEMORY_METRICS = new Set(['Allocated Memory', ...GENERATIONS.map((_, index) => `Gen${index}Collects`)]);

const DIAGNOSER_METRICS: Record.ReadonlyRecord<string, { readonly metric: string; readonly budget?: 'zero-tolerance'; readonly sampling?: 'exact' }> = {
    CompletedWorkItemCount: { metric: 'work_items' },
    LockContentionCount: { metric: 'lock_contentions' },
    ExceptionFrequency: { metric: 'exceptions', budget: 'zero-tolerance', sampling: 'exact' },
};

const SAMPLED_METRICS: Record.ReadonlyRecord<string, Omit<Case['metrics'][string], 'rounds' | 'samples'>> = {
    instructions: { budget: 'instructions' },
    cycles: { unit: 'cycles' },
    energy_nj: { unit: 'nJ' },
    ...Struct.Record(['gc_pause_ns', 'jit_ns'], { unit: 'ns', sampling: 'context' } as const),
    jit_methods: { sampling: 'context' },
};

// --- [TYPES] ---------------------------------------------------------------------------

type Case = (typeof Suite.Case)['Encoded'];

const Positive = Schema.Int.check(Schema.isGreaterThan(0));

const Benchmark = Schema.Struct({
    ...Struct.Record(['DisplayInfo', 'FullName'], Schema.NonEmptyString),
    Statistics: Schema.NullOr(Schema.Record(Schema.String, Schema.Unknown)),
    Measurements: Schema.Array(Schema.Struct({ ...Struct.Record(['IterationMode', 'IterationStage'], Schema.String), ...Struct.Record(['LaunchIndex', 'IterationIndex', 'Operations'], Schema.Int), Nanoseconds: Schema.Finite })),
    Memory: Schema.Struct({ ...Struct.Record(GENERATIONS, Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))), TotalOperations: Positive, BytesAllocatedPerOperation: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.NullOr) }).pipe(Schema.NullOr, Schema.optionalKey),
    Metrics: Schema.Struct({ Value: Schema.Finite, Descriptor: Schema.Struct({ Id: Schema.NonEmptyString, Unit: Schema.NonEmptyString, TheGreaterTheBetter: Schema.Boolean }) }).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
});

const FullJson = Schema.fromJsonString(
    Schema.Struct({
        HostEnvironmentInfo: Schema.Struct({
            HasAttachedDebugger: Schema.Boolean,
            Configuration: Schema.String,
            ...Struct.Record(['ProcessorName', 'BenchmarkDotNetVersion', 'RuntimeVersion', 'DotNetCliVersion'], Schema.NullOr(Schema.String).pipe(Schema.optionalKey)),
            PhysicalCoreCount: Positive.pipe(Schema.NullOr, Schema.optionalKey),
        }),
        Benchmarks: Schema.Array(Benchmark),
    }),
);

const Samples = Schema.Struct({
    launches: Schema.Array(Positive).check(Schema.isMinLength(2)).pipe(Schema.optionalKey),
    series: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyArray(Schema.Finite)),
    host: Schema.Struct({ p_core_ratio: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) }),
    error: Schema.optionalKey(Schema.NonEmptyString),
});

const SampleFile = Schema.fromJsonString(Schema.Record(Schema.NonEmptyString, Samples));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBenchmarkDotNet = Effect.fnUntraced(function* (
    reports: readonly { readonly file: string; readonly text: string; readonly framework?: string; readonly samples?: readonly { readonly file: string; readonly text: string }[] }[],
    { includeJob = false, required = [] }: { readonly includeJob?: boolean; readonly required?: readonly string[] } = {},
) {
    const decoded = yield* Effect.forEach(
        reports,
        Effect.fnUntraced(function* ({ file, text, framework, samples: files = [] }) {
            const { HostEnvironmentInfo: host, Benchmarks } = yield* NxWorkspace.decode(FullJson, file)(text);
            const samples = (yield* Effect.forEach(files, (each) => NxWorkspace.decode(SampleFile, each.file)(each.text))).flatMap(Record.toEntries);
            const byName = Map.groupBy(samples, ([name]) => name);
            const unmatched = Array.difference([...byName.keys()], Benchmarks.map(Struct.get('FullName')));
            const cases = Benchmarks.map((benchmark) =>
                measured(
                    [...Array.fromNullishOr(framework), includeJob ? benchmark.DisplayInfo : benchmark.FullName].join(' :: '),
                    benchmark,
                    (byName.get(benchmark.FullName) ?? []).map(([, sample]) => sample),
                    required,
                ),
            );
            const faults = [
                ...(host.HasAttachedDebugger || host.Configuration !== 'RELEASE' ? ['BenchmarkDotNet requires an optimized assembly run without an attached debugger'] : []),
                ...unmatched.map((name) => `${name}: sample files have no corresponding benchmark in the full JSON report`),
                ...(byName.size > 0 && new Set(Benchmarks.map(Struct.get('FullName'))).size < Benchmarks.length ? ['Sample files cannot distinguish multiple jobs with the same benchmark name'] : []),
                ...cases.flatMap(Struct.get('faults')),
            ];
            yield* faults.length === 0 ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet reports disagree or lack measurements', findings: faults }, file);
            return { host, benchmarks: cases.map(Struct.get('entry')), pCoreRatios: samples.flatMap(([, sample]) => Array.fromNullishOr(sample.host.p_core_ratio)) };
        }),
    );
    const host = decoded[0]?.host;
    const versions = [host?.RuntimeVersion, host?.BenchmarkDotNetVersion, host?.DotNetCliVersion];
    const pCoreRatios = decoded.flatMap(Struct.get('pCoreRatios'));
    const measurement: (typeof Suite.Measurement)['Encoded'] = {
        host: {
            ...(Predicate.isNotNullish(host?.ProcessorName) && { cpuModel: host.ProcessorName }),
            ...(Predicate.isNotNullish(host?.PhysicalCoreCount) && { cpuCores: host.PhysicalCoreCount }),
            ...(versions.every(Predicate.isNotNullish) && { toolchain: versions.join(' / ') }),
            ...(Array.isArrayNonEmpty(pCoreRatios) && { pCoreRatio: Array.min(pCoreRatios, Number.Order) }),
        },
        benchmarks: decoded.flatMap(Struct.get('benchmarks')),
    };
    return measurement;
});

const measured = (name: string, { Statistics, Measurements, Memory, Metrics }: typeof Benchmark.Type, samples: readonly (typeof Samples.Type)[], required: readonly string[]): { readonly entry: Case; readonly faults: readonly string[] } => {
    const rows = Measurements.filter(({ IterationMode, IterationStage }) => IterationMode === 'Workload' && IterationStage === 'Actual');
    const declared = samples.flatMap(({ launches }) => Array.fromNullishOr(launches));
    const byLaunch = Map.groupBy(rows.keys(), (index) => rows[index]?.LaunchIndex);
    const inProcess = declared.length > 0 && byLaunch.size === 1 && byLaunch.has(0);
    const launches = (inProcess ? Array.mapAccum(declared[0] ?? [], 0, (offset, count) => [offset + count, [...rows.keys()].slice(offset, offset + count)] as const)[1] : [...byLaunch.values()]).filter(Array.isArrayNonEmpty);
    const sizes = launches.map(({ length }) => length);
    const repeated = launches.some((launch) => new Set(launch.map((index) => rows[index]?.IterationIndex)).size !== launch.length);
    const byRound = (values: Array.NonEmptyReadonlyArray<number>) => {
        const rounds = launches.map(Array.map((index) => Array.getUnsafe(values, index)));
        return Array.isArrayNonEmpty(rounds) ? { rounds } : { samples: values };
    };
    const metrics = [
        ...Array.fromNullishOr(Memory).flatMap(({ BytesAllocatedPerOperation, TotalOperations, ...collections }) => [
            ...Array.fromNullishOr(BytesAllocatedPerOperation).map((value) => ['alloc_bytes', { samples: Array.make(value), unit: 'bytes', budget: 'ceiling' }] as const),
            ...GENERATIONS.map((key, index) => [`gen${index}_collections`, { samples: Array.make(collections[key] / TotalOperations), budget: 'ceiling' }] as const),
        ]),
        ...(Metrics ?? [])
            .filter(({ Descriptor }) => !MEMORY_METRICS.has(Descriptor.Id))
            .map(({ Value, Descriptor: { Id, Unit, TheGreaterTheBetter } }) => {
                const { metric, ...contract } = DIAGNOSER_METRICS[Id] ?? { metric: Id };
                return [metric, { budget: 'ceiling', ...contract, samples: Array.make(Value), ...(Unit !== 'Count' && { unit: Unit === 'B' ? 'bytes' : Unit }), polarity: TheGreaterTheBetter ? 'higher' : 'lower' }] as const;
            }),
        ...samples.flatMap((sample) => Record.toEntries(sample.series).map(([metric, values]) => [metric, { ...(sample.launches === undefined && values.length === rows.length ? byRound(values) : { samples: values }), ...(SAMPLED_METRICS[metric] ?? { unit: metric.endsWith('_bytes') ? 'bytes' : 'ns' }) }] as const)),
    ];
    const names = ['wall_ns', ...metrics.map(([metric]) => metric)];
    const collisions = Array.dedupe(names.filter((metric, index) => names.indexOf(metric) !== index));
    const missing = Array.difference([...required, ...(names.includes('cycles') || names.includes('instructions') ? ['cycles', 'instructions'] : [])], names);
    const uneven = samples.flatMap(({ launches: launchSizes, series }) => {
        const expected = launchSizes?.at(-1) ?? rows.length;
        return Record.toEntries(series).flatMap(([metric, { length }]) => (length === expected ? [] : [`${metric}: got ${length}, expected ${expected} actual workload samples${launchSizes === undefined ? '' : ' for the final launch'}`]));
    });
    const wall = rows.map(({ Nanoseconds, Operations }) => Nanoseconds / Operations);
    return {
        entry: Array.isArrayNonEmpty(wall) && Statistics !== null ? { name, metrics: { ...Record.fromEntries(metrics), wall_ns: { ...byRound(wall), unit: 'ns' } } } : { name, metrics: {}, error: 'BenchmarkDotNet produced no successful Actual Workload measurements' },
        faults: [
            ...samples.flatMap(({ error }) => Array.fromNullishOr(error)),
            ...(Number.sumAll(sizes) === rows.length && declared.every(Equal.equals(sizes)) ? [] : ['Declared launch sizes do not match the actual workload measurements']),
            ...uneven,
            ...(repeated || rows.some(({ Operations, Nanoseconds }) => Operations <= 0 || Nanoseconds <= 0) ? ['Actual workload measurements contain duplicate indices or invalid operations or nanoseconds'] : []),
            ...(collisions.length === 0 ? [] : [`BenchmarkDotNet metric ids repeat: ${collisions.join(', ')}`]),
            ...(missing.length === 0 ? [] : [`incomplete diagnoser readings: ${missing.join(', ')}`]),
        ].map((fault) => `${name}: ${fault}`),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBenchmarkDotNet };
