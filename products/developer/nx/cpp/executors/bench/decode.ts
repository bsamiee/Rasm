import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Function, Number, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations']);
const METRICS: Record.ReadonlyRecord<string, Partial<Omit<Suite['benchmarks'][number]['metrics'][string], 'samples' | 'rounds'>>> = {
    ns: { unit: 'ns' },
    us: { unit: 'us' },
    ms: { unit: 'ms' },
    s: { unit: 's' },
    bytes: { budget: 'ceiling', unit: 'bytes' },
    cpu_ns: { unit: 'ns' },
    wall_ns: { unit: 'ns' },
    gpu_ns: { unit: 'ns' },
    alloc_count: { budget: 'zero-tolerance' },
    alloc_bytes: { budget: 'ceiling', unit: 'bytes' },
    live_bytes: { budget: 'zero-tolerance', unit: 'bytes' },
    peak_bytes: { budget: 'ceiling', unit: 'bytes' },
    instructions: { budget: 'instructions' },
    energy_nj: { unit: 'nJ' },
    items_per_second: { unit: 'items/s' },
    bytes_per_second: { unit: 'bytes/s' },
    mpix_per_sec: { unit: 'MPix/s' },
    ipc: { polarity: 'higher', sampling: 'context' },
    pcore_ratio: { polarity: 'higher', sampling: 'context' },
};
const CANONICAL: Record.ReadonlyRecord<string, string> = {
    cpu_time: 'cpu_ns',
    real_time: 'wall_ns',
    allocs_per_iter: 'alloc_count',
    max_bytes_used: 'peak_bytes',
    instructions_per_iter: 'instructions',
    energy_nj_per_iter: 'energy_nj',
};
const MEMORY_METRICS: Record.ReadonlyRecord<string, string> = { total_allocated_bytes: 'alloc_bytes', net_heap_growth: 'live_bytes' };
const SCALES: Record.ReadonlyRecord<string, (value: number, row: { readonly unit: keyof typeof TIME_UNIT_NS; readonly memoryIterations: number }) => number> = {
    cpu_time: (value, { unit }) => value * TIME_UNIT_NS[unit],
    real_time: (value, { unit }) => value * TIME_UNIT_NS[unit],
    total_allocated_bytes: (value, { memoryIterations }) => value / memoryIterations,
    net_heap_growth: (value, { memoryIterations }) => value / memoryIterations,
};
const CONDITIONS: Record.ReadonlyRecord<'thermal_state' | 'power_source' | 'low_power_mode', (value: string) => boolean> = {
    thermal_state: (value) => value !== 'nominal',
    power_source: (value) => value === 'battery',
    low_power_mode: (value) => value === 'true',
};

// --- [MODELS] --------------------------------------------------------------------------

const finite = Schema.is(Schema.Finite);

const GoogleBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        context: Schema.optionalKey(
            Schema.Struct({
                date: Schema.optionalKey(Schema.String),
                num_cpus: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
                library_version: Schema.optionalKey(Schema.NonEmptyString),
                library_build_type: Schema.optionalKey(Schema.NonEmptyString),
                dry_run: Schema.optionalKey(Schema.String),
                gpu: Schema.optionalKey(Schema.NonEmptyString),
                ...Struct.Record(Struct.keys(CONDITIONS), Schema.optionalKey(Schema.String)),
            }),
        ),
        benchmarks: Schema.Array(
            Schema.StructWithRest(
                Schema.Struct({
                    name: Schema.NonEmptyString,
                    run_name: Schema.optionalKey(Schema.NonEmptyString),
                    run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
                    time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
                    memory_iterations: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
                    error_occurred: Schema.optionalKey(Schema.Boolean),
                    error_message: Schema.optionalKey(Schema.String),
                    skipped: Schema.optionalKey(Schema.Boolean),
                    skip_message: Schema.optionalKey(Schema.String),
                    threads: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
                }),
                [Schema.Record(Schema.String, Schema.Unknown)],
            ),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGoogleBenchmark = (text: string, suiteName: string, subject: string): Effect.Effect<Suite, NxError> =>
    NxWorkspace.decode(
        GoogleBenchmarkJson,
        subject,
    )(text).pipe(
        Effect.flatMap((decoded) => {
            const { context } = decoded;
            const refusals =
                context?.dry_run === 'true'
                    ? []
                    : Record.toEntries(CONDITIONS).flatMap(([key, refuses]) => {
                          const value = context?.[key];
                          return value !== undefined && refuses(value) ? [`${key}=${value}`] : [];
                      });
            return Array.match(refusals, {
                onEmpty: () => Effect.succeed(decoded),
                onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'a measured run needs nominal thermal state, external power, and Low Power Mode off', findings }, subject)),
            });
        }),
        Effect.map(({ benchmarks, context }) => {
            const grouped = Array.groupBy(
                benchmarks.filter((entry) => entry.error_occurred === true || entry.skipped === true || entry.run_type !== 'aggregate'),
                (entry) => entry.run_name ?? entry.name,
            );
            const entries = Record.collect(grouped, (name, rows) => ({
                name,
                ...Option.match(
                    Array.findFirst(rows, (entry) => entry.error_occurred === true || entry.skipped === true),
                    {
                        onSome: (fault) => ({ metrics: {}, ...(fault.error_occurred === true && { error: fault.error_message ?? 'benchmark reported error' }), ...(fault.skipped === true && { skipped: true, skipReason: fault.skip_message ?? 'benchmark reported skip' }) }),
                        onNone: () => {
                            const perOperation = rows.every((row) => row.memory_iterations !== undefined);
                            const reported = Array.groupBy(
                                rows.flatMap(({ time_unit: unit = 'ns', memory_iterations: memoryIterations = 1, ...row }) =>
                                    Record.toEntries(
                                        Record.filterMap(row, (value, key) => {
                                            const scale = Record.has(MEMORY_METRICS, key) && !perOperation ? Function.identity : (SCALES[key] ?? Function.identity);
                                            return finite(value) && !RUN_FIELDS.has(key) ? Result.succeed(scale(value, { unit, memoryIterations })) : Result.failVoid;
                                        }),
                                    ),
                                ),
                                ([metric]) => metric,
                            );
                            const picked = Record.toEntries(reported).map(([raw, series]) => {
                                const canonical = raw === 'real_time' && name.split('/').includes('manual_time') ? 'gpu_ns' : (CANONICAL[raw] ?? raw);
                                const metric = perOperation ? (MEMORY_METRICS[canonical] ?? canonical) : canonical;
                                const suffix = /(?<!_per)_(?<unit>[a-z]+)$/u.exec(metric)?.groups?.['unit'];
                                return [
                                    metric,
                                    {
                                        polarity: Suite.inferPolarity(metric),
                                        budget: 'latency' as const,
                                        sampling: Record.has(MEMORY_METRICS, raw) && !perOperation ? ('context' as const) : ('sampled' as const),
                                        ...(suffix !== undefined && METRICS[suffix]),
                                        ...METRICS[metric],
                                        samples: Array.map(series, ([, value]) => value),
                                    },
                                ] as const;
                            });
                            const metrics = Record.fromEntries(picked);
                            const repeated = Record.keys(
                                Record.filter(
                                    Array.groupBy(picked, ([metric]) => metric),
                                    ({ length }) => length > 1,
                                ),
                            );
                            const incomplete = picked.flatMap(([metric, { samples }]) => (samples.length === rows.length ? [] : [metric]));
                            const errors = [
                                ...(repeated.length === 0 ? [] : [`repeated metrics ${repeated.join(', ')}`]),
                                ...(incomplete.length === 0 ? [] : [`incomplete repetitions for ${incomplete.join(', ')}`]),
                                ...(context?.dry_run !== 'true' && rows.some((row) => row.threads === 1 && finite(row['pcore_ratio']) && !Number.between(row['pcore_ratio'], { minimum: 0.98, maximum: 1 })) ? ['P-core residency outside the measurement range'] : []),
                            ];
                            return { metrics, ...(Array.isReadonlyArrayNonEmpty(errors) && { error: errors.join(', ') }) };
                        },
                    },
                ),
            }));
            return {
                ecosystem: 'cpp',
                suite: suiteName,
                host: {
                    platform,
                    arch,
                    ...(context?.date !== undefined && { capturedAt: context.date }),
                    ...(context?.num_cpus !== undefined && { cpuCores: context.num_cpus }),
                    ...(context?.gpu !== undefined && { gpu: context.gpu }),
                    ...(context?.library_version !== undefined && { toolchain: [context.library_version, ...Array.fromNullishOr(context.library_build_type)].join('-') }),
                },
                benchmarks: entries,
            };
        }),
        Effect.flatMap(NxWorkspace.decode(Suite, subject)),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeGoogleBenchmark };
