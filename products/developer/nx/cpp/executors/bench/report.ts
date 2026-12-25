import { matchesGlob } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Data, Number, Option, Record, Result, Schema, SchemaGetter, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations']);
const METADATA = ['compiler', 'perf_event_paranoid', 'user_interactive_qos'] as const;
const CONDITIONS: Record.ReadonlyRecord<'thermal_state' | 'power_source' | 'low_power_mode', ReadonlySet<string>> = { thermal_state: new Set(['fair', 'serious', 'critical']), power_source: new Set(['battery']), low_power_mode: new Set(['true']) };
const NATIVE: typeof Classes.Type = { cpu_ns: { unit: 'ns' }, wall_ns: { unit: 'ns' }, gpu_ns: { unit: 'ns' }, items_per_second: { unit: 'items/s', sampling: 'context' }, bytes_per_second: { unit: 'bytes/s', sampling: 'context' } };

// --- [TYPES] ---------------------------------------------------------------------------

const isFiniteNumber = Schema.is(Schema.Finite);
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
const Note = Schema.fromJsonString(Schema.Struct({ sites: Schema.Array(CallSite) }));
const Context = Schema.StructWithRest(
    Schema.Struct({
        ...Struct.Record([...METADATA, ...Struct.keys(CONDITIONS), 'date'] as const, Schema.optionalKey(Schema.String)),
        ...Struct.Record(['library_version', 'library_build_type', 'gpu'] as const, Schema.optionalKey(Schema.NonEmptyString)),
        num_cpus: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        counting: Schema.optionalKey(Schema.Literals(['true', 'false'])),
        counting_environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.fromJsonString, Schema.optionalKey),
    }),
    [Schema.Record(Schema.TemplateLiteral(['metrics/', Schema.String]), Schema.fromJsonString(Classes))],
);
const Row = Schema.StructWithRest(
    Schema.Struct({
        name: Schema.NonEmptyString,
        run_name: Schema.optionalKey(Schema.NonEmptyString),
        run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
        time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
        ...Struct.Record(['label', 'error_message', 'skip_message'], Schema.optionalKey(Schema.String)),
        ...Struct.Record(['invalid', 'oracle', 'p_core_ratio'], Schema.optionalKey(Schema.Finite)),
        ...Struct.Record(['error_occurred', 'skipped'], Schema.optionalKey(Schema.Boolean)),
    }),
    [Schema.Record(Schema.String, Schema.Unknown)],
);

class Report extends Data.Class<{ readonly measurement: (typeof Suite.Measurement)['Encoded']; readonly conditions: readonly string[]; readonly environment: Record.ReadonlyRecord<string, string>; readonly counting?: 'true' | 'false' }> {
    static readonly Json = Schema.fromJsonString(Schema.Struct({ context: Schema.optionalKey(Context), benchmarks: Schema.Array(Row) })).pipe(
        Schema.decodeTo(Schema.instanceOf(Report), {
            decode: SchemaGetter.transform(({ benchmarks, context = {} }) => {
                const { counting_environment: environment = {}, ...report } = context;
                const rows = benchmarks.filter((row) => row.error_occurred === true || row.skipped === true || row.run_type !== 'aggregate');
                const classes: typeof Classes.Type = { ...NATIVE, ...Record.fromEntries(Object.values(report).flatMap((held) => (typeof held === 'object' ? Record.toEntries(held) : []))) };
                const placements = rows.filter(({ invalid = 0 }) => invalid === 0).flatMap((row) => Array.fromNullishOr(row.p_core_ratio));
                const runtimeFlags = METADATA.flatMap((key) => Array.fromNullishOr(report[key]).map((value) => `${key}=${value}`));
                const host = {
                    ...(Array.isReadonlyArrayNonEmpty(placements) && { pCoreRatio: Array.min(placements, Number.Order) }),
                    ...(Array.isReadonlyArrayNonEmpty(runtimeFlags) && { runtimeFlags }),
                    ...(report.date !== undefined && { capturedAt: report.date }),
                    ...(report.num_cpus !== undefined && { cpuCores: report.num_cpus }),
                    ...(report.gpu !== undefined && { gpu: report.gpu }),
                    ...(report.library_version !== undefined && { toolchain: [report.library_version, ...Array.fromNullishOr(report.library_build_type)].join('-') }),
                };
                const conditions = Record.toEntries(CONDITIONS).flatMap(([key, distorting]) =>
                    Array.fromNullishOr(report[key])
                        .filter((value) => distorting.has(value))
                        .map((value) => `${key}=${value}`),
                );
                const cases = Array.groupBy(rows, (row) => row.run_name ?? row.name);
                return new Report({ measurement: { host, benchmarks: Record.collect(cases, (name, held) => measured(name, held, classes)) }, conditions, environment, ...Struct.pick(report, ['counting']) });
            }),
            encode: SchemaGetter.forbidden(() => 'a measurement keeps no Google Benchmark report'),
        }),
    );

    beside(counted: Report): (typeof Suite.Measurement)['Encoded'] {
        const cases = Record.fromIterableBy(counted.measurement.benchmarks, Struct.get('name'));
        return {
            ...this.measurement,
            benchmarks: this.measurement.benchmarks.map((entry) => {
                const held = cases[entry.name];
                const readings = Record.filter(held?.metrics ?? {}, (series, metric) => !Suite.isTiming(metric, series));
                const mismatched = entry.digest !== undefined && held?.digest !== undefined && entry.digest !== held.digest;
                const errors = Array.dedupe([...Array.fromNullishOr(entry.error), ...Array.fromNullishOr(held === undefined ? 'the counting process skipped it' : held.error), ...(mismatched ? ['workload digest differs between timing and counting processes'] : [])]);
                return { ...Struct.omit(entry, ['notes']), ...(held?.notes !== undefined && { notes: held.notes }), metrics: { ...readings, ...entry.metrics }, ...(errors.length > 0 && { error: errors.join(', ') }) };
            }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatted = (value: number) => globalThis.Number(value.toPrecision(6)).toString();
const decodeNote = Schema.decodeOption(Note);

const measured = (name: string, held: Array.NonEmptyReadonlyArray<typeof Row.Type>, classes: typeof Classes.Type): (typeof Suite.Case)['Encoded'] => {
    const fault = held.find((row) => row.error_occurred === true || row.skipped === true);
    const readings = held.flatMap((row) => {
        const { invalid = 0, time_unit: unit = 'ns' } = row;
        const timed: Record.ReadonlyRecord<string, string> = { cpu_time: 'cpu_ns', real_time: row.name.split('/').includes('manual_time') ? 'gpu_ns' : 'wall_ns' };
        return Object.entries(row).flatMap(([field, value]) => (isFiniteNumber(value) && !RUN_FIELDS.has(field) ? [{ metric: timed[field] ?? field, value: timed[field] === undefined ? value : value * TIME_UNIT_NS[unit], thrown: invalid !== 0 }] : []));
    });
    const [series, unclassified] = Array.partition(Record.toEntries(Array.groupBy(readings, Struct.get('metric'))), ([metric, all]) => {
        const classification = classes[metric] ?? Record.toEntries(classes).find(([pattern]) => matchesGlob(metric, pattern))?.[1];
        return classification === undefined ? Result.fail(metric) : Result.succeed({ metric, classification, kept: all.filter(({ thrown }) => !thrown || !Suite.isTiming(metric, classification)), thrown: all.some(Struct.get('thrown')) });
    });
    const uneven = series.filter(({ kept, thrown }) => kept.length > 0 && kept.length < held.length && !thrown).map(Struct.get('metric'));
    const errors = [...(unclassified.length === 0 ? [] : [`unclassified counter ${unclassified.join(', ')}`]), ...(uneven.length === 0 ? [] : [`incomplete repetitions for ${uneven.join(', ')}`])];
    const metrics = Record.fromEntries(series.flatMap(({ metric, classification, kept }) => Array.match(kept, { onEmpty: () => [], onNonEmpty: (values) => [[metric, { ...classification, samples: Array.map(values, Struct.get('value')) }] as const] })));
    const sites = held
        .flatMap(({ label }) => Option.fromUndefinedOr(label).pipe(Option.flatMap(decodeNote), Option.toArray))
        .slice(0, 1)
        .flatMap(Struct.get('sites'));
    const notes = Record.collect(
        Array.groupBy(sites, ({ stack }) => Array.match(stack, { onEmpty: () => 'unattributed call sites', onNonEmpty: Array.join(' < ') })),
        (stack, same) => ({ stack, allocations: Number.sumAll(same.map(Struct.get('allocations'))), bytes: Number.sumAll(same.map(Struct.get('bytes'))) }),
    )
        .filter(({ allocations, bytes }) => allocations !== 0 || bytes !== 0)
        .toSorted((left, right) => right.bytes - left.bytes)
        .map(({ stack, allocations, bytes }) => `${formatted(allocations)} allocations, ${formatted(bytes)} bytes per iteration in ${stack}`);
    return {
        name,
        ...(held[0].oracle !== undefined && { digest: held[0].oracle.toString(16) }),
        ...(notes.length > 0 && { notes }),
        ...(fault === undefined ? { metrics, ...(errors.length > 0 && { error: errors.join(', ') }) } : { metrics: {}, error: fault.error_message ?? fault.skip_message ?? (fault.error_occurred === true ? 'benchmark reported error' : 'benchmark reported skip') }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Report };
