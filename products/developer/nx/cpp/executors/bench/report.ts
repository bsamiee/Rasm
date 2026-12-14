import { matchesGlob } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Data, Effect, Number, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations']);
const METADATA = ['compiler', 'perf_event_paranoid', 'user_interactive_qos'] as const;
const CONDITIONS: Record.ReadonlyRecord<'thermal_state' | 'power_source' | 'low_power_mode', ReadonlySet<string>> = { thermal_state: new Set(['fair', 'serious', 'critical']), power_source: new Set(['battery']), low_power_mode: new Set(['true']) };
const NATIVE: typeof Classes.Type = { cpu_ns: { unit: 'ns' }, wall_ns: { unit: 'ns' }, gpu_ns: { unit: 'ns' }, items_per_second: { unit: 'items/s', sampling: 'context' }, bytes_per_second: { unit: 'bytes/s', sampling: 'context' } };

// --- [MODELS] --------------------------------------------------------------------------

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
const Note = Schema.fromJsonString(Schema.Struct({ sites: Schema.Array(CallSite), counts: Schema.Array(Schema.NonEmptyString) }));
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
const GoogleBenchmarkJson = Schema.fromJsonString(Schema.Struct({ context: Schema.optionalKey(Context), benchmarks: Schema.Array(Row) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatted = (value: number) => globalThis.Number(value.toPrecision(6)).toString();

// --- [COMPOSITION] ---------------------------------------------------------------------

class Report extends Data.Class<{
    readonly suite: Suite;
    readonly classes: typeof Classes.Type;
    readonly sites: Record.ReadonlyRecord<string, readonly (typeof CallSite.Type)[]>;
    readonly conditions: readonly string[];
    readonly environment: Record.ReadonlyRecord<string, string>;
    readonly counting?: 'true' | 'false';
}> {
    static readonly decode = Effect.fnUntraced(function* (text: string, suiteName: string, subject: string, inherited?: typeof Classes.Type) {
        const { benchmarks, context = {} } = yield* BenchmarkError.decode(GoogleBenchmarkJson, subject)(text);
        const { counting_environment: environment = {}, ...report } = context;
        const rows = benchmarks.filter((row) => row.error_occurred === true || row.skipped === true || row.run_type !== 'aggregate');
        const cases = Array.groupBy(rows, (row) => row.run_name ?? row.name);
        const parsedNotes = Record.map(cases, (held) => held.flatMap(({ label }) => Array.fromNullishOr(label)).flatMap((label) => Option.toArray(Schema.decodeOption(Note)(label))));
        const sites = Record.map(parsedNotes, (stated) => stated[0]?.sites ?? []);
        const classes: typeof Classes.Type = {
            ...NATIVE,
            ...inherited,
            ...Record.fromEntries(Object.values(report).flatMap((held) => (typeof held === 'object' ? Record.toEntries(held) : []))),
            ...Record.fromEntries(Array.dedupe(Record.values(parsedNotes).flatMap((stated) => stated.flatMap(Struct.get('counts')))).map((name) => [name, { budget: 'ceiling', sampling: 'exact' }] as const)),
        };
        const placements = rows.filter(({ invalid = 0 }) => invalid === 0).flatMap((row) => Array.fromNullishOr(row.p_core_ratio));
        const runtimeFlags = METADATA.flatMap((key) => Array.fromNullishOr(report[key]).map((value) => `${key}=${value}`));
        const suite = yield* BenchmarkError.decode(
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
                    return Object.entries(row).flatMap(([field, value]) => (isFiniteNumber(value) && !RUN_FIELDS.has(field) ? [{ metric: timed[field] ?? field, value: timed[field] === undefined ? value : value * TIME_UNIT_NS[unit], thrown: invalid !== 0 }] : []));
                });
                const [series, unclassified] = Array.partition(Record.toEntries(Array.groupBy(readings, Struct.get('metric'))), ([metric, all]) => {
                    const classification = classes[metric] ?? Record.toEntries(classes).find(([pattern]) => matchesGlob(metric, pattern))?.[1];
                    return classification === undefined ? Result.fail(metric) : Result.succeed({ metric, classification, kept: all.filter(({ thrown }) => !thrown || !Suite.isTiming(metric, classification)), thrown: all.some(Struct.get('thrown')) });
                });
                const uneven = series.filter(({ kept, thrown }) => kept.length > 0 && kept.length < held.length && !thrown).map(Struct.get('metric'));
                const errors = [...(inherited !== undefined || unclassified.length === 0 ? [] : [`unclassified counter ${unclassified.join(', ')}`]), ...(uneven.length === 0 ? [] : [`incomplete repetitions for ${uneven.join(', ')}`])];
                const metrics = Record.fromEntries(
                    series.flatMap(({ metric, classification, kept }) =>
                        Array.match(kept, { onEmpty: () => [], onNonEmpty: (values) => [[metric, { polarity: Suite.inferPolarity(metric), budget: 'latency' as const, sampling: 'sampled' as const, ...classification, samples: Array.map(values, Struct.get('value')) }] as const] }),
                    ),
                );
                return {
                    name,
                    ...(held[0].oracle !== undefined && { digest: held[0].oracle.toString(16) }),
                    ...(fault === undefined
                        ? { metrics, ...(errors.length > 0 && { error: errors.join(', ') }) }
                        : { metrics: {}, ...(fault.error_occurred === true && { error: fault.error_message ?? 'benchmark reported error' }), ...(fault.skipped === true && { skipped: true, skipReason: fault.skip_message ?? 'benchmark reported skip' }) }),
                };
            }),
        });
        const conditions = Record.toEntries(CONDITIONS).flatMap(([key, distorting]) =>
            Array.fromNullishOr(report[key])
                .filter((v) => distorting.has(v))
                .map((v) => `${key}=${v}`),
        );
        return new Report({ suite, classes, sites, environment, conditions, ...Struct.pick(report, ['counting']) });
    });

    causes(name: string) {
        const grouped = Array.groupBy(this.sites[name] ?? [], ({ stack }) => Array.match(stack, { onEmpty: () => 'callers past the site table', onNonEmpty: Array.join(' < ') }));
        return Record.collect(grouped, (stack, same) => ({ stack, allocations: Number.sumAll(same.map(Struct.get('allocations'))), bytes: Number.sumAll(same.map(Struct.get('bytes'))) }))
            .filter(({ allocations, bytes }) => allocations !== 0 || bytes !== 0)
            .toSorted((l, r) => r.bytes - l.bytes)
            .map(({ stack, allocations, bytes }) => `${formatted(allocations)} allocations, ${formatted(bytes)} bytes per iteration in ${stack}`);
    }

    get counts() {
        return new Report({ ...this, suite: new Suite({ ...this.suite, benchmarks: this.suite.benchmarks.map((e) => ({ ...e, metrics: Record.filter(e.metrics, (s, m) => !Suite.isTiming(m, s)) })) }) });
    }

    beside(ledger: Report) {
        return new Report({
            ...this,
            classes: { ...this.classes, ...ledger.classes },
            sites: ledger.sites,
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
