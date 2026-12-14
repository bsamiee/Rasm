import { matchesGlob } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations']);
const CONDITIONS: Record.ReadonlyRecord<'thermal_state' | 'power_source' | 'low_power_mode', ReadonlySet<string>> = {
    thermal_state: new Set(['fair', 'serious', 'critical']),
    power_source: new Set(['battery']),
    low_power_mode: new Set(['true']),
};

// --- [MODELS] --------------------------------------------------------------------------

const metadata = ['compiler', 'perf_event_paranoid', 'user_interactive_qos'] as const;
const finite = Schema.is(Schema.Finite);

const Classification = Schema.Struct({
    unit: Schema.optionalKey(Schema.NonEmptyString),
    budget: Schema.optionalKey(Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions'])),
    polarity: Schema.optionalKey(Schema.Literals(['lower', 'higher'])),
    sampling: Schema.optionalKey(Schema.Literals(['exact', 'sampled', 'context'])),
});

const CallSite = Schema.Struct({ stack: Schema.Array(Schema.String), allocations: Schema.Finite, bytes: Schema.Finite });

const Classes = Schema.Record(Schema.String, Classification);

const Note = Schema.fromJsonString(Schema.Struct({ defects: Schema.Array(Schema.NonEmptyString), sites: Schema.Array(CallSite), counts: Schema.Array(Schema.NonEmptyString) }));

const Fields = Schema.Struct({
    name: Schema.NonEmptyString,
    run_name: Schema.optionalKey(Schema.NonEmptyString),
    run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
    label: Schema.optionalKey(Schema.String),
    time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
    invalid: Schema.optionalKey(Schema.Finite),
    oracle: Schema.optionalKey(Schema.Finite),
    p_core_ratio: Schema.optionalKey(Schema.Finite),
    error_occurred: Schema.optionalKey(Schema.Boolean),
    error_message: Schema.optionalKey(Schema.String),
    skipped: Schema.optionalKey(Schema.Boolean),
    skip_message: Schema.optionalKey(Schema.String),
});

const BenchmarkRow = Schema.StructWithRest(Fields, [Schema.Record(Schema.String, Schema.Unknown)]);

const GoogleBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        context: Schema.optionalKey(
            Schema.StructWithRest(
                Schema.Struct({
                    ...Struct.Record([...metadata, ...Struct.keys(CONDITIONS), 'date'] as const, Schema.optionalKey(Schema.String)),
                    ...Struct.Record(['library_version', 'library_build_type', 'gpu'] as const, Schema.optionalKey(Schema.NonEmptyString)),
                    num_cpus: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
                    counting: Schema.optionalKey(Schema.Literals(['true', 'false'])),
                    counting_environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.fromJsonString, Schema.optionalKey),
                }),
                [Schema.Record(Schema.TemplateLiteral(['metrics/', Schema.String]), Schema.fromJsonString(Classes))],
            ),
        ),
        benchmarks: Schema.Array(BenchmarkRow),
    }),
);

// --- [TABLES] --------------------------------------------------------------------------

const NATIVE: typeof Classes.Type = {
    cpu_ns: { unit: 'ns' },
    wall_ns: { unit: 'ns' },
    gpu_ns: { unit: 'ns' },
    items_per_second: { unit: 'items/s', sampling: 'context' },
    bytes_per_second: { unit: 'bytes/s', sampling: 'context' },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

class Report extends Schema.Class<Report, { readonly brand: unique symbol }>('Report')({
    suite: Suite,
    classes: Classes,
    notes: Schema.Record(Schema.String, Schema.Struct({ sites: CallSite.pipe(Schema.Array, Schema.Option), thrown: Schema.Array(Schema.String) })),
    conditions: Schema.Array(Schema.String),
    environment: Schema.Record(Schema.String, Schema.String),
    counting: Schema.optionalKey(Schema.Literals(['true', 'false'])),
}) {
    static readonly decode = (text: string, suiteName: string, subject: string, inherited?: typeof Classes.Type) =>
        NxWorkspace.decode(
            GoogleBenchmarkJson,
            subject,
        )(text).pipe(
            Effect.flatMap(({ benchmarks, context = {} }) => {
                const { counting_environment: environment = {}, ...report } = context;
                const rows = benchmarks.filter((row) => row.error_occurred === true || row.skipped === true || row.run_type !== 'aggregate');
                const cases = Array.groupBy(rows, (row) => row.run_name ?? row.name);
                const notes = Record.map(cases, (held) => {
                    const labels = held.flatMap(({ label }) => Array.fromNullishOr(label));
                    const stated = labels.flatMap((label) => Option.toArray(Schema.decodeOption(Note)(label)));
                    const reasons = Array.isReadonlyArrayNonEmpty(stated) ? stated.flatMap(({ defects }) => defects) : labels;
                    return {
                        sites: Option.map(Array.head(stated), Struct.get('sites')),
                        counts: Array.dedupe(stated.flatMap(({ counts }) => counts)),
                        thrown: held.some(({ invalid = 0 }) => invalid !== 0) ? reasons : [],
                    };
                });
                const classes: typeof Classes.Type = {
                    ...NATIVE,
                    ...inherited,
                    ...Record.fromEntries(Object.values(report).flatMap((held) => (typeof held === 'object' ? Record.toEntries(held) : []))),
                    ...Record.fromEntries(Record.values(notes).flatMap(({ counts }) => counts.map((name) => [name, { budget: 'ceiling', sampling: 'exact' }] as const))),
                };
                const placements = rows.filter(({ invalid = 0 }) => invalid === 0).flatMap((row) => Array.fromNullishOr(row.p_core_ratio));
                const runtimeFlags = metadata.flatMap((key) => Array.fromNullishOr(report[key]).map((value) => `${key}=${value}`));
                return NxWorkspace.decode(
                    Suite,
                    subject,
                )({
                    ecosystem: 'cpp',
                    suite: suiteName,
                    host: {
                        platform,
                        arch,
                        ...(Array.isReadonlyArrayNonEmpty(placements) && { pCoreRatio: Array.min(placements, Number.Order) }),
                        ...(Array.isReadonlyArrayNonEmpty(runtimeFlags) && { runtimeFlags }),
                        ...(report.date !== undefined && { capturedAt: report.date }),
                        ...(report.num_cpus !== undefined && { cpuCores: report.num_cpus }),
                        ...(report.gpu !== undefined && { gpu: report.gpu }),
                        ...(report.library_version !== undefined && { toolchain: [report.library_version, ...Array.fromNullishOr(report.library_build_type)].join('-') }),
                    },
                    benchmarks: Record.collect(cases, (name, held) => {
                        const fault = held.find((row) => row.error_occurred === true || row.skipped === true);
                        const readings = held.flatMap((row) => {
                            const { invalid = 0, time_unit: unit = 'ns' } = row;
                            const timed: Record.ReadonlyRecord<string, string> = { cpu_time: 'cpu_ns', real_time: row.name.split('/').includes('manual_time') ? 'gpu_ns' : 'wall_ns' };
                            return Object.entries(row).flatMap(([field, value]) => (finite(value) && !RUN_FIELDS.has(field) ? [{ metric: timed[field] ?? field, value: timed[field] === undefined ? value : value * TIME_UNIT_NS[unit], thrown: invalid !== 0 }] : []));
                        });
                        const [series, unclassified] = Array.partition(Record.toEntries(Array.groupBy(readings, Struct.get('metric'))), ([metric, all]) => {
                            const classification = classes[metric] ?? Record.toEntries(classes).find(([pattern]) => matchesGlob(metric, pattern))?.[1];
                            return classification === undefined ? Result.fail(metric) : Result.succeed({ metric, classification, kept: all.filter(({ thrown }) => !thrown || !Suite.isTiming(metric, classification)), thrown: all.some(Struct.get('thrown')) });
                        });
                        const uneven = series.filter(({ kept, thrown }) => kept.length > 0 && kept.length < held.length && !thrown).map(Struct.get('metric'));
                        const errors = [...(inherited !== undefined || unclassified.length === 0 ? [] : [`unclassified counter ${unclassified.join(', ')}`]), ...(uneven.length === 0 ? [] : [`incomplete repetitions for ${uneven.join(', ')}`])];
                        const metrics = Record.fromEntries(
                            series.flatMap(({ metric, classification, kept }) =>
                                Array.match(kept, {
                                    onEmpty: () => [],
                                    onNonEmpty: (values) => [[metric, { polarity: Suite.inferPolarity(metric), budget: 'latency' as const, sampling: 'sampled' as const, ...classification, samples: Array.map(values, Struct.get('value')) }] as const],
                                }),
                            ),
                        );
                        return {
                            name,
                            ...(held[0].oracle !== undefined && { digest: held[0].oracle.toString(16) }),
                            ...(fault === undefined
                                ? { metrics, ...(errors.length > 0 && { error: errors.join(', ') }) }
                                : {
                                      metrics: {},
                                      ...(fault.error_occurred === true && { error: fault.error_message ?? 'benchmark reported error' }),
                                      ...(fault.skipped === true && { skipped: true, skipReason: fault.skip_message ?? 'benchmark reported skip' }),
                                  }),
                        };
                    }),
                }).pipe(
                    Effect.map(
                        (suite) =>
                            new Report({
                                suite,
                                classes,
                                notes,
                                environment,
                                ...Struct.pick(report, ['counting']),
                                conditions: Record.toEntries(CONDITIONS).flatMap(([key, distorting]) =>
                                    Array.fromNullishOr(report[key])
                                        .filter((value) => distorting.has(value))
                                        .map((value) => `${key}=${value}`),
                                ),
                            }),
                    ),
                );
            }),
        );

    get valid() {
        return Record.fromIterableWith(
            this.suite.benchmarks.filter(({ error, skipped }) => error === undefined && skipped !== true),
            (entry) => [entry.name, entry] as const,
        );
    }

    get counts() {
        return new Report({
            ...this,
            suite: new Suite({ ...this.suite, benchmarks: this.suite.benchmarks.map((entry) => ({ ...entry, metrics: Record.filter(entry.metrics, (series, metric) => !Suite.isTiming(metric, series)) })) }),
        });
    }

    sites(name: string) {
        return Option.flatMap(Record.get(this.notes, name), Struct.get('sites'));
    }

    beside(ledger: Report) {
        return new Report({
            ...this,
            classes: { ...this.classes, ...ledger.classes },
            notes: Record.map(this.notes, (note, name) => ({ ...note, sites: ledger.sites(name) })),
            suite: new Suite({
                ...this.suite,
                benchmarks: this.suite.benchmarks.map((entry) => {
                    const counted = ledger.suite.benchmarks.find(({ name }) => name === entry.name);
                    const errors = Array.dedupe([...Array.fromNullishOr(entry.error), ...(counted === undefined ? ['the counting process skipped it'] : Array.fromNullishOr(counted.error))]);
                    return { ...entry, metrics: { ...counted?.metrics, ...entry.metrics }, ...(errors.length > 0 && { error: errors.join(', ') }) };
                }),
            }),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Report };
