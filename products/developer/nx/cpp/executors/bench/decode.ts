import { hash } from 'node:crypto';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Formatter, Function, Number, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations', 'memory_pass']);
const METRICS: Record.ReadonlyRecord<string, Partial<Omit<Suite['benchmarks'][number]['metrics'][string], 'samples' | 'rounds'>>> = {
    ns: { unit: 'ns' },
    bytes: { budget: 'ceiling', unit: 'bytes' },
    invocations: { budget: 'ceiling' },
    residency_allocations: { budget: 'ceiling' },
    fragments_passed: { sampling: 'context' },
    ...Struct.Record(['simd_width', 'max_threads_per_threadgroup', 'occupancy_ratio'] as const, { polarity: 'higher', sampling: 'context' } as const),
    ...Struct.Record(['gpu_execute_ms', 'kernel_submit_ms'] as const, { unit: 'ms' }),
    ...Struct.Record(['total_allocated_bytes', 'net_heap_growth'] as const, { sampling: 'context', unit: 'bytes' } as const),
    cycles: {},
    ...Struct.Record(['branch_misses', 'cache_misses', 'lock_contention', 'objc_retain', 'objc_release', 'objc_autorelease', 'objc_msg_send'] as const, { budget: 'ceiling' } as const),
    alloc_count: { budget: 'zero-tolerance' },
    live_bytes: { budget: 'zero-tolerance', unit: 'bytes' },
    instructions: { budget: 'instructions' },
    energy_nj: { unit: 'nJ' },
    items_per_second: { unit: 'items/s', sampling: 'context' },
    bytes_per_second: { unit: 'bytes/s', sampling: 'context' },
    mpix_per_sec: { unit: 'MPix/s' },
    ...Struct.Record(['ipc', 'p_ipc', 'pcore_ratio', 'p_core_ratio'] as const, { polarity: 'higher', sampling: 'context' } as const),
    denoised_mse: { sampling: 'context' },
};
const CANONICAL: Record.ReadonlyRecord<string, string> = {
    'branch-misses': 'branch_misses',
    'cache-misses': 'cache_misses',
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

const metadata = ['compiler', 'perf_event_paranoid', 'user_interactive_qos'] as const;
const positive = Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)));
const quantity = (metric: string) => METRICS[metric] ?? METRICS[metric.slice(metric.lastIndexOf('_') + 1)];
const finite = Schema.is(Schema.Finite);

const GoogleBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        context: Schema.optionalKey(
            Schema.Struct({
                ...Struct.Record(metadata, Schema.optionalKey(Schema.String)),
                date: Schema.optionalKey(Schema.String),
                num_cpus: positive,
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
                    memory_iterations: positive,
                    measured_iterations: positive,
                    repetitions: positive,
                    repetition_index: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))),
                    p_core_ratio: Schema.optionalKey(Schema.Finite),
                    error_occurred: Schema.optionalKey(Schema.Boolean),
                    error_message: Schema.optionalKey(Schema.String),
                    skipped: Schema.optionalKey(Schema.Boolean),
                    skip_message: Schema.optionalKey(Schema.String),
                    threads: positive,
                }),
                [Schema.Record(Schema.String, Schema.Unknown)],
            ),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGoogleBenchmark = (text: string, suiteName: string, subject: string, workload = '', expected?: number): Effect.Effect<Suite, NxError> =>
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
            const placements = benchmarks.flatMap((row) => (row.run_type === 'aggregate' ? [] : Array.fromNullishOr(row.p_core_ratio)));
            const runtimeFlags = metadata.flatMap((key) => Array.fromNullishOr(context?.[key]).map((value) => `${key}=${value}`));
            const grouped = Array.groupBy(
                benchmarks.filter((entry) => entry.error_occurred === true || entry.skipped === true || entry.run_type !== 'aggregate'),
                (entry) => entry.run_name ?? entry.name,
            );
            const entries = Record.collect(grouped, (name, rows) => ({
                name,
                digest: hash('sha256', Formatter.formatJson([suiteName, name, workload])),
                ...Option.match(
                    Array.findFirst(rows, (entry) => entry.error_occurred === true || entry.skipped === true),
                    {
                        onSome: (fault) => ({ metrics: {}, ...(fault.error_occurred === true && { error: fault.error_message ?? 'benchmark reported error' }), ...(fault.skipped === true && { skipped: true, skipReason: fault.skip_message ?? 'benchmark reported skip' }) }),
                        onNone: () => {
                            const perOperation = rows.every((row) => (row.memory_iterations ?? row.measured_iterations) !== undefined);
                            const repetitions = expected ?? rows[0].repetitions;
                            const indices = rows.flatMap(({ repetition_index: index }) => Array.fromNullishOr(index));
                            const valid = (repetitions === undefined || rows.length === repetitions) && (indices.length === 0 || (new Set(indices).size === rows.length && indices.every((index) => index < rows.length)));
                            const reported = Array.groupBy(
                                rows.flatMap(({ time_unit: unit = 'ns', measured_iterations: measured, memory_iterations: memoryIterations = measured ?? 1, ...row }) =>
                                    Record.toEntries(
                                        Record.filterMap(row, (value, key) => {
                                            const scale = Record.has(MEMORY_METRICS, key) && !perOperation ? Function.identity : (SCALES[key] ?? Function.identity);
                                            return finite(value) && !RUN_FIELDS.has(key) && !key.startsWith('alloc_count@') && !key.startsWith('alloc_bytes@') ? Result.succeed(scale(value, { unit, memoryIterations })) : Result.failVoid;
                                        }),
                                    ),
                                ),
                                ([metric]) => metric,
                            );
                            const picked = Record.toEntries(reported).map(([raw, series]) => {
                                const canonical = raw === 'real_time' && name.split('/').includes('manual_time') ? 'gpu_ns' : (CANONICAL[raw] ?? raw);
                                const metric = perOperation ? (MEMORY_METRICS[canonical] ?? canonical) : canonical;
                                return [
                                    metric,
                                    {
                                        polarity: Suite.inferPolarity(metric),
                                        budget: 'latency' as const,
                                        sampling: 'sampled' as const,
                                        ...quantity(metric),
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
                                ...(!valid || rows.some((row) => row.repetitions !== undefined && row.repetitions !== rows.length) ? ['incomplete or duplicate repetition indices'] : []),
                                ...(rows.some((row) => row.measured_iterations !== undefined && row.memory_iterations !== undefined && row.measured_iterations !== row.memory_iterations) ? ['inconsistent memory iteration counts'] : []),
                                ...Record.keys(metrics)
                                    .filter((metric) => quantity(metric) === undefined)
                                    .map((metric) => `unclassified counter ${metric}`),
                                ...(repeated.length === 0 ? [] : [`repeated metrics ${repeated.join(', ')}`]),
                                ...(incomplete.length === 0 ? [] : [`incomplete repetitions for ${incomplete.join(', ')}`]),
                                ...(context?.dry_run !== 'true' && rows.some((row) => row.threads === 1 && [row.p_core_ratio, row['pcore_ratio']].some((ratio) => finite(ratio) && !Number.between(ratio, { minimum: 0.98, maximum: 1 }))) ? ['P-core residency outside the measurement range'] : []),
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
                    ...(Array.isReadonlyArrayNonEmpty(placements) && { pCoreRatio: Array.min(placements, Number.Order) }),
                    ...(Array.isReadonlyArrayNonEmpty(runtimeFlags) && { runtimeFlags }),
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
