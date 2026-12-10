import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const METRICS = {
    cpu_time: { polarity: 'lower', budget: 'latency', unit: 'ns' },
    real_time: { polarity: 'lower', budget: 'latency', unit: 'ns' },
    gpu_time_ms: { polarity: 'lower', budget: 'latency', unit: 'ms' },
    cpu_encode_ms: { polarity: 'lower', budget: 'latency', unit: 'ms' },
    kernel_submit_ms: { polarity: 'lower', budget: 'latency', unit: 'ms' },
    instructions_per_iter: { polarity: 'lower', budget: 'instructions' },
    p_instructions_per_iter: { polarity: 'lower', budget: 'instructions' },
    allocs_per_iter: { polarity: 'lower', budget: 'zero-tolerance' },
    net_heap_growth: { polarity: 'lower', budget: 'zero-tolerance', unit: 'bytes' },
    max_bytes_used: { polarity: 'lower', budget: 'ceiling', unit: 'bytes' },
    total_allocated_bytes: { polarity: 'lower', budget: 'ceiling', unit: 'bytes' },
    phys_footprint_bytes: { polarity: 'lower', budget: 'ceiling', unit: 'bytes' },
    interval_max_phys_footprint_bytes: { polarity: 'lower', budget: 'ceiling', unit: 'bytes' },
    cycles_per_iter: { polarity: 'lower', budget: 'latency' },
    p_cycles_per_iter: { polarity: 'lower', budget: 'latency' },
    e_instructions_per_iter: { polarity: 'lower', budget: 'instructions' },
    energy_nj_per_iter: { polarity: 'lower', budget: 'latency', unit: 'nJ' },
    p_energy_nj_per_iter: { polarity: 'lower', budget: 'latency', unit: 'nJ' },
    idle_wakeups: { polarity: 'lower', budget: 'latency' },
    items_per_second: { polarity: 'higher', budget: 'latency', unit: 'items/s' },
    bytes_per_second: { polarity: 'higher', budget: 'latency', unit: 'bytes/s' },
    mpix_per_sec: { polarity: 'higher', budget: 'latency', unit: 'MPix/s' },
    ipc: { polarity: 'higher', budget: 'latency' },
    pcore_ratio: { polarity: 'higher', budget: 'latency' },
} as const satisfies Record.ReadonlyRecord<string, Omit<Suite['benchmarks'][number]['metrics'][string], 'samples'>>;

// --- [MODELS] --------------------------------------------------------------------------

const GoogleBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        context: Schema.optionalKey(Schema.Struct({ date: Schema.optionalKey(Schema.String), num_cpus: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))) })),
        benchmarks: Schema.Array(
            Schema.Struct({
                name: Schema.NonEmptyString,
                run_name: Schema.optionalKey(Schema.NonEmptyString),
                run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
                time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
                error_occurred: Schema.optionalKey(Schema.Boolean),
                error_message: Schema.optionalKey(Schema.String),
                skipped: Schema.optionalKey(Schema.Boolean),
                skip_message: Schema.optionalKey(Schema.String),
                ...Struct.Record(Struct.keys(METRICS), Schema.optionalKey(Schema.Finite)),
            }).check(Schema.makeFilter((row) => row.error_occurred === true || row.skipped === true || row.run_type === 'aggregate' || Struct.keys(METRICS).some((key) => row[key] !== undefined), { expected: 'iteration with measured samples' })),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGoogleBenchmark = (text: string, suiteName: string, subject: string): Effect.Effect<Suite, NxError> =>
    Schema.decodeEffect(GoogleBenchmarkJson)(text).pipe(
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
                            const metrics = Record.fromEntries(
                                Array.filterMap(Record.toEntries(METRICS), ([key, spec]) => {
                                    const samples = rows.flatMap((row) => Array.fromNullishOr(row[key]).map((value) => (key === 'cpu_time' || key === 'real_time' ? value * TIME_UNIT_NS[row.time_unit ?? 'ns'] : value)));
                                    return Array.isReadonlyArrayNonEmpty(samples) ? Result.succeed([key, { ...spec, samples }] as const) : Result.failVoid;
                                }),
                            );
                            const incomplete = Record.keys(Record.filter(metrics, ({ samples }) => samples.length !== rows.length));
                            return { metrics, ...(Array.isReadonlyArrayNonEmpty(incomplete) && { error: `incomplete repetitions for ${incomplete.join(', ')}` }) };
                        },
                    },
                ),
            }));
            return { ecosystem: 'cpp', suite: suiteName, host: { platform, arch, ...(context?.date !== undefined && { capturedAt: context.date }), ...(context?.num_cpus !== undefined && { cpuCores: context.num_cpus }) }, benchmarks: entries };
        }),
        Effect.flatMap(Schema.decodeEffect(Suite)),
        Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeGoogleBenchmark };
