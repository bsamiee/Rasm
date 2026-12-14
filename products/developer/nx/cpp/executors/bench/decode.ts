import { hash } from 'node:crypto';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Formatter, Number, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations', 'memory_iterations']);
const CONDITIONS: Record.ReadonlyRecord<'thermal_state' | 'power_source' | 'low_power_mode', (value: string) => boolean> = {
    thermal_state: (value) => value !== 'nominal',
    power_source: (value) => value === 'battery',
    low_power_mode: (value) => value === 'true',
};

// --- [MODELS] --------------------------------------------------------------------------

const metadata = ['compiler', 'perf_event_paranoid', 'user_interactive_qos'] as const;
const positive = Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)));
const finite = Schema.is(Schema.Finite);

const Classification = Schema.Struct({
    unit: Schema.optionalKey(Schema.NonEmptyString),
    budget: Schema.optionalKey(Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions'])),
    polarity: Schema.optionalKey(Schema.Literals(['lower', 'higher'])),
    sampling: Schema.optionalKey(Schema.Literals(['exact', 'sampled', 'context'])),
});

const BenchmarkRow = Schema.Struct({
    name: Schema.NonEmptyString,
    run_name: Schema.optionalKey(Schema.NonEmptyString),
    run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
    label: Schema.optionalKey(Schema.String),
    time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
    memory_iterations: positive,
    repetitions: positive,
    repetition_index: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))),
    invalid: Schema.optionalKey(Schema.Finite),
    p_core_ratio: Schema.optionalKey(Schema.Finite),
    error_occurred: Schema.optionalKey(Schema.Boolean),
    error_message: Schema.optionalKey(Schema.String),
    skipped: Schema.optionalKey(Schema.Boolean),
    skip_message: Schema.optionalKey(Schema.String),
});

const GoogleBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        context: Schema.optionalKey(
            Schema.StructWithRest(
                Schema.Struct({
                    ...Struct.Record([...metadata, ...Struct.keys(CONDITIONS), 'date'] as const, Schema.optionalKey(Schema.String)),
                    ...Struct.Record(['library_version', 'library_build_type', 'gpu'] as const, Schema.optionalKey(Schema.NonEmptyString)),
                    num_cpus: positive,
                    counting_environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.fromJsonString, Schema.optionalKey),
                }),
                [Schema.Record(Schema.TemplateLiteral(['metrics/', Schema.String]), Schema.fromJsonString(Schema.Record(Schema.String, Classification)))],
            ),
        ),
        benchmarks: Schema.Array(Schema.StructWithRest(BenchmarkRow, [Schema.Record(Schema.String, Schema.Unknown)])),
    }),
);

// --- [TABLES] --------------------------------------------------------------------------

// Counters a suite leaves undeclared, by whole name or by the unit ending it
const COUNTERS: Record.ReadonlyRecord<string, typeof Classification.Type> = {
    ns: { unit: 'ns' },
    ms: { unit: 'ms' },
    cycles: {},
    instructions: { budget: 'instructions' },
    bytes: { budget: 'ceiling', unit: 'bytes' },
    invocations: { budget: 'ceiling' },
    residency_allocations: { budget: 'ceiling' },
    items_per_second: { unit: 'items/s', sampling: 'context' },
    bytes_per_second: { unit: 'bytes/s', sampling: 'context' },
    mpix_per_sec: { unit: 'MPix/s' },
    ...Struct.Record(['fragments_passed', 'denoised_mse'] as const, { sampling: 'context' } as const),
    ...Struct.Record(['simd_width', 'max_threads_per_threadgroup', 'occupancy_ratio'] as const, { polarity: 'higher', sampling: 'context' } as const),
};

// Fields Google Benchmark writes itself, its allocator totals covering one operation only after division by the iterations it counted
const nativeFields = ({ name, time_unit: unit = 'ns', memory_iterations: counted }: typeof BenchmarkRow.Type): Record.ReadonlyRecord<string, typeof Classification.Type & { readonly metric: string; readonly scale?: number }> => ({
    cpu_time: { metric: 'cpu_ns', scale: TIME_UNIT_NS[unit], unit: 'ns' },
    real_time: { metric: name.split('/').includes('manual_time') ? 'gpu_ns' : 'wall_ns', scale: TIME_UNIT_NS[unit], unit: 'ns' },
    'branch-misses': { metric: 'branch_misses', budget: 'ceiling' },
    'cache-misses': { metric: 'cache_misses', budget: 'ceiling' },
    allocs_per_iter: { metric: 'alloc_count', budget: 'zero-tolerance' },
    max_bytes_used: { metric: 'peak_bytes', budget: 'ceiling', unit: 'bytes' },
    ...(counted === undefined
        ? {
              total_allocated_bytes: { metric: 'total_allocated_bytes', sampling: 'context', unit: 'bytes' },
              net_heap_growth: { metric: 'net_heap_growth', sampling: 'context', unit: 'bytes' },
          }
        : {
              total_allocated_bytes: { metric: 'alloc_bytes', scale: 1 / counted, budget: 'ceiling', unit: 'bytes' },
              net_heap_growth: { metric: 'live_bytes', scale: 1 / counted, budget: 'zero-tolerance', unit: 'bytes' },
          }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

// Returns the environment a second run of the executable takes to count beside the suite its timing run reported
const decodeGoogleBenchmark = (text: string, suiteName: string, subject: string, { workload = '', repetitions: expected, diagnostic = false }: { readonly workload?: string; readonly repetitions?: number; readonly diagnostic?: boolean } = {}) =>
    NxWorkspace.decode(
        GoogleBenchmarkJson,
        subject,
    )(text).pipe(
        Effect.tap(({ context }) =>
            Array.match(
                diagnostic
                    ? []
                    : Record.toEntries(CONDITIONS).flatMap(([key, refuses]) =>
                          Array.fromNullishOr(context?.[key])
                              .filter(refuses)
                              .map((value) => `${key}=${value}`),
                      ),
                {
                    onEmpty: () => Effect.void,
                    onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'a measured run needs nominal thermal state, external power, and Low Power Mode off', findings }, subject)),
                },
            ),
        ),
        Effect.flatMap(({ benchmarks, context = {} }) => {
            const { counting_environment: counting = {}, ...report } = context;
            const rows = benchmarks.filter((row) => row.error_occurred === true || row.skipped === true || row.run_type !== 'aggregate');
            const holds = ({ invalid = 0 }: (typeof rows)[number]) => diagnostic || invalid === 0;
            const placements = rows.filter(holds).flatMap((row) => Array.fromNullishOr(row.p_core_ratio));
            const runtimeFlags = metadata.flatMap((key) => Array.fromNullishOr(report[key]).map((value) => `${key}=${value}`));
            const declared = Record.fromEntries(Object.values(report).flatMap((held) => (typeof held === 'object' ? Record.toEntries(held) : [])));
            const classOf = (metric: string) => declared[metric] ?? COUNTERS[metric] ?? COUNTERS[metric.slice(metric.lastIndexOf('_') + 1)];
            const entries = Record.collect(
                Array.groupBy(rows, (row) => row.run_name ?? row.name),
                (name, repeats) => {
                    const fault = repeats.find((row) => row.error_occurred === true || row.skipped === true);
                    const kept = repeats.filter(holds);
                    const indices = repeats.flatMap(({ repetition_index: index }) => Array.fromNullishOr(index));
                    const complete = [expected, ...repeats.map((row) => row.repetitions)].every((count) => count === undefined || count === repeats.length) && (indices.length === 0 || (new Set(indices).size === repeats.length && indices.every((index) => index < repeats.length)));
                    const series = Array.groupBy(
                        repeats.map((row) => (holds(row) ? row : Struct.pick(row, ['name', 'invalid']))).flatMap((row) => {
                            const native = nativeFields(row);
                            return Object.entries(row).flatMap(([field, value]) => {
                                const { metric = field, scale = 1, ...own } = native[field] ?? {};
                                return finite(value) && !RUN_FIELDS.has(field) ? [{ field, metric, value: value * scale, own: native[field] === undefined ? classOf(metric) : own }] : [];
                            });
                        }),
                        Struct.get('metric'),
                    );
                    const metrics = Record.map(series, (readings, metric) => ({
                        polarity: Suite.inferPolarity(metric),
                        budget: 'latency' as const,
                        sampling: 'sampled' as const,
                        ...Array.headNonEmpty(readings).own,
                        samples: Array.map(readings, Struct.get('value')),
                    }));
                    const failures = (kind: string, fails: (readings: Array.NonEmptyArray<(typeof series)[string][number]>, metric: string) => boolean) => Array.match(Record.keys(Record.filter(series, fails)), { onEmpty: () => [], onNonEmpty: (found) => [`${kind} ${found.join(', ')}`] });
                    const errors = [
                        ...(complete ? [] : ['incomplete or duplicate repetition indices']),
                        ...(kept.length * 2 > repeats.length ? [] : [`${repeats.length - kept.length} of ${repeats.length} repetitions invalid: ${Array.dedupe(repeats.flatMap(({ label }) => Array.fromNullishOr(label))).join(', ')}`]),
                        ...failures('unclassified counter', ([{ own }]) => own === undefined),
                        ...failures('repeated metrics', (readings) => new Set(readings.map(Struct.get('field'))).size > 1),
                        ...failures('incomplete repetitions for', (readings, metric) => metric !== 'invalid' && readings.length < kept.length),
                    ];
                    return {
                        name,
                        digest: hash('sha256', Formatter.formatJson([suiteName, name, workload])),
                        ...(fault === undefined
                            ? { metrics, ...(Array.isReadonlyArrayNonEmpty(errors) && { error: errors.join(', ') }) }
                            : { metrics: {}, ...(fault.error_occurred === true && { error: fault.error_message ?? 'benchmark reported error' }), ...(fault.skipped === true && { skipped: true, skipReason: fault.skip_message ?? 'benchmark reported skip' }) }),
                    };
                },
            );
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
                benchmarks: entries,
            }).pipe(Effect.map((suite) => ({ suite, counting })));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeGoogleBenchmark };
