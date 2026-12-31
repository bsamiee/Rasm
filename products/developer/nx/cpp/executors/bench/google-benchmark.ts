import { matchesGlob } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Data, Number, Option, Record, Result, Schema, SchemaGetter, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DISTORTIONS: Record.ReadonlyRecord<'thermal_state' | 'power_source' | 'low_power_mode', ReadonlySet<string>> = { thermal_state: new Set(['fair', 'serious', 'critical']), power_source: new Set(['battery']), low_power_mode: new Set(['true']) };
const RATES: typeof Classes.Type = { items_per_second: { unit: 'items/s', sampling: 'context' }, bytes_per_second: { unit: 'bytes/s', sampling: 'context' } };
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations']);
const RUNTIME_FLAGS = ['compiler', 'perf_event_paranoid', 'user_interactive_qos'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Measured = (typeof Suite.Measurement)['Encoded'];

const CallSite = Schema.Struct({ stack: Schema.Array(Schema.String), ...Struct.Record(['allocations', 'bytes'], Schema.Finite) });

const Classes = Schema.Record(
    Schema.String,
    Schema.Struct({
        unit: Schema.optionalKey(Schema.NonEmptyString),
        budget: Schema.optionalKey(Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions'])),
        polarity: Schema.optionalKey(Schema.Literals(['lower', 'higher'])),
        sampling: Schema.optionalKey(Schema.Literals(['exact', 'sampled', 'context'])),
    }),
);

const Label = Schema.fromJsonString(Schema.Struct({ sites: Schema.Array(CallSite) }));

const Context = Schema.StructWithRest(
    Schema.Struct({
        ...Struct.Record([...RUNTIME_FLAGS, ...Struct.keys(DISTORTIONS), 'date'] as const, Schema.optionalKey(Schema.String)),
        ...Struct.Record(['library_version', 'library_build_type', 'gpu'] as const, Schema.optionalKey(Schema.NonEmptyString)),
        num_cpus: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        counting: Schema.optionalKey(Schema.Literals(['true', 'false'])),
        counting_environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.fromJsonString, Schema.optionalKey),
    }),
    [Schema.Record(Schema.TemplateLiteral(['metrics/', Schema.String]), Schema.fromJsonString(Classes))],
);

const Run = Schema.StructWithRest(
    Schema.Struct({
        name: Schema.NonEmptyString,
        run_name: Schema.optionalKey(Schema.NonEmptyString),
        run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
        time_unit: Schema.optionalKey(Schema.Literals(['ns', 'us', 'ms', 's'])),
        ...Struct.Record(['label', 'error_message', 'skip_message'], Schema.optionalKey(Schema.String)),
        ...Struct.Record(['invalid', 'digest', 'p_core_ratio'], Schema.optionalKey(Schema.Finite)),
        ...Struct.Record(['error_occurred', 'skipped'], Schema.optionalKey(Schema.Boolean)),
    }),
    [Schema.Record(Schema.String, Schema.Unknown)],
);

class GoogleBenchmark extends Data.Class<{ readonly measurement: Measured; readonly distortions: readonly string[]; readonly countingEnvironment: Record.ReadonlyRecord<string, string>; readonly isCounting: boolean }> {
    static readonly Json = Schema.fromJsonString(Schema.Struct({ context: Schema.optionalKey(Context), benchmarks: Schema.Array(Run) })).pipe(
        Schema.decodeTo(Schema.instanceOf(GoogleBenchmark), {
            decode: SchemaGetter.transform(({ benchmarks, context = {} }) => {
                const { counting_environment: countingEnvironment = {}, counting, ...facts } = context;
                const runs = benchmarks.filter((run) => run.error_occurred === true || run.skipped === true || run.run_type !== 'aggregate');
                const classes: typeof Classes.Type = { ...RATES, ...Record.fromEntries(Object.values(facts).flatMap((fact) => (typeof fact === 'object' ? Record.toEntries(fact) : []))) };
                const pCoreRatios = runs.filter(({ invalid = 0 }) => invalid === 0).flatMap((run) => Array.fromNullishOr(run.p_core_ratio));
                const runtimeFlags = RUNTIME_FLAGS.flatMap((key) => Array.fromNullishOr(facts[key]).map((value) => `${key}=${value}`));
                const host = {
                    ...(Array.isReadonlyArrayNonEmpty(pCoreRatios) && { pCoreRatio: Array.min(pCoreRatios, Number.Order) }),
                    ...(Array.isReadonlyArrayNonEmpty(runtimeFlags) && { runtimeFlags }),
                    ...(facts.date !== undefined && { capturedAt: facts.date }),
                    ...(facts.num_cpus !== undefined && { cpuCores: facts.num_cpus }),
                    ...(facts.gpu !== undefined && { gpu: facts.gpu }),
                    ...(facts.library_version !== undefined && { toolchain: [facts.library_version, ...Array.fromNullishOr(facts.library_build_type)].join('-') }),
                };
                const distortions = Record.collect(DISTORTIONS, (key, distorting) => Array.fromNullishOr(facts[key]).flatMap((value) => (distorting.has(value) ? [`${key}=${value}`] : []))).flat();
                const cases = Array.groupBy(runs, (run) => run.run_name ?? run.name);
                return new GoogleBenchmark({ measurement: { host, benchmarks: Record.collect(cases, (name, caseRuns) => measured(name, caseRuns, classes)) }, distortions, countingEnvironment, isCounting: counting === 'true' });
            }),
            encode: SchemaGetter.forbidden(() => 'a measurement keeps no Google Benchmark report'),
        }),
    );

    withCounts(counted: GoogleBenchmark): Measured {
        const cases = Record.fromIterableBy(counted.measurement.benchmarks, Struct.get('name'));
        return {
            ...this.measurement,
            benchmarks: this.measurement.benchmarks.map((entry) => {
                const countedCase: Measured['benchmarks'][number] = cases[entry.name] ?? { name: entry.name, metrics: {}, error: 'the counting process skipped it' };
                const { metrics, digest = entry.digest, error = Record.isEmptyReadonlyRecord(countedCase.metrics) ? 'the counting process recorded no metrics' : undefined, notes } = countedCase;
                const counts = Record.filter(metrics, (series, metric) => !Suite.isTiming(metric, series));
                const errors = Array.dedupe([...Array.fromNullishOr(entry.error), ...Array.fromNullishOr(error), ...(digest === entry.digest || entry.digest === undefined ? [] : ['workload digest differs between timing and counting processes'])]);
                return { ...Struct.omit(entry, ['notes']), ...(notes !== undefined && { notes }), metrics: { ...counts, ...entry.metrics }, ...(errors.length > 0 && { error: errors.join(', ') }) };
            }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLabel = Schema.decodeOption(Label);
const isFiniteNumber = Schema.is(Schema.Finite);

const allocationNotes = (runs: Array.NonEmptyReadonlyArray<typeof Run.Type>): readonly string[] => {
    const sites = Array.findFirst(runs, ({ label }) => Option.flatMap(Option.fromUndefinedOr(label), decodeLabel)).pipe(Option.match({ onNone: () => [], onSome: Struct.get('sites') }));
    const rounded = (value: number) => globalThis.Number(value.toPrecision(6));
    return Record.collect(
        Array.groupBy(sites, ({ stack }) => Array.match(stack, { onEmpty: () => 'unattributed call sites', onNonEmpty: Array.join(' < ') })),
        (stack, same) => ({ stack, allocations: rounded(Number.sumAll(same.map(Struct.get('allocations')))), bytes: rounded(Number.sumAll(same.map(Struct.get('bytes')))) }),
    )
        .filter(({ allocations, bytes }) => allocations !== 0 || bytes !== 0)
        .toSorted((left, right) => right.bytes - left.bytes)
        .map(({ stack, allocations, bytes }) => `${allocations} allocations, ${bytes} bytes per iteration in ${stack}`);
};

const measured = (name: string, runs: Array.NonEmptyReadonlyArray<typeof Run.Type>, classes: typeof Classes.Type): Measured['benchmarks'][number] => {
    const [{ time_unit: unit = 'ns', digest }] = runs;
    const times: Record.ReadonlyRecord<string, string> = { cpu_time: 'cpu_ns', real_time: name.split('/').includes('manual_time') ? 'gpu_ns' : 'wall_ns' };
    const metricClasses: typeof Classes.Type = { ...classes, ...Record.fromIterableWith(Object.values(times), (metric) => [metric, { unit }]) };
    const fault = runs.find((run) => run.error_occurred === true || run.skipped === true);
    const readings = runs.flatMap((run) => Object.entries(run).flatMap(([field, value]) => (isFiniteNumber(value) && !RUN_FIELDS.has(field) ? [{ metric: times[field] ?? field, value, thrown: (run.invalid ?? 0) !== 0 }] : [])));
    const [series, unclassified] = Array.partition(Record.toEntries(Array.groupBy(readings, Struct.get('metric'))), ([metric, all]) => {
        const metricClass = metricClasses[metric] ?? Record.toEntries(metricClasses).find(([pattern]) => matchesGlob(metric, pattern))?.[1];
        return metricClass === undefined ? Result.fail(metric) : Result.succeed({ metric, metricClass, validReadings: all.filter(({ thrown }) => !thrown || !Suite.isTiming(metric, metricClass)), complete: all.length === runs.length || all.some(Struct.get('thrown')) });
    });
    const uneven = series.filter(({ complete }) => !complete).map(Struct.get('metric'));
    const errors = [...(unclassified.length === 0 ? [] : [`unclassified counter ${unclassified.join(', ')}`]), ...(uneven.length === 0 ? [] : [`incomplete repetitions for ${uneven.join(', ')}`])];
    const metrics = Record.fromEntries(series.flatMap(({ metric, metricClass, validReadings }) => Array.match(validReadings, { onEmpty: () => [], onNonEmpty: (values) => [[metric, { ...metricClass, samples: Array.map(values, Struct.get('value')) }] as const] })));
    const notes = allocationNotes(runs);
    return {
        name,
        ...(digest !== undefined && { digest: digest.toString(16) }),
        ...(notes.length > 0 && { notes }),
        ...(fault === undefined ? { metrics, ...(errors.length > 0 && { error: errors.join(', ') }) } : { metrics: {}, error: fault.error_message ?? fault.skip_message ?? (fault.error_occurred === true ? 'benchmark reported error' : 'benchmark reported skip') }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { GoogleBenchmark };
