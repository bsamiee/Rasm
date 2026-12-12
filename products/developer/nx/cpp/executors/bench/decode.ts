import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const RUN_FIELDS = new Set(['family_index', 'per_family_instance_index', 'repetitions', 'repetition_index', 'threads', 'iterations']);
const METRICS: Record.ReadonlyRecord<string, Partial<Omit<Suite['benchmarks'][number]['metrics'][string], 'samples' | 'rounds'>>> = {
    ns: { unit: 'ns' },
    us: { unit: 'us' },
    ms: { unit: 'ms' },
    s: { unit: 's' },
    bytes: { budget: 'ceiling', unit: 'bytes' },
    cpu_time: { unit: 'ns' },
    real_time: { unit: 'ns' },
    allocs_per_iter: { budget: 'zero-tolerance' },
    net_heap_growth: { budget: 'zero-tolerance', unit: 'bytes' },
    max_bytes_used: { budget: 'ceiling', unit: 'bytes' },
    energy_nj_per_iter: { unit: 'nJ' },
    p_energy_nj_per_iter: { unit: 'nJ' },
    items_per_second: { unit: 'items/s' },
    bytes_per_second: { unit: 'bytes/s' },
    mpix_per_sec: { unit: 'MPix/s' },
    pcore_ratio: { polarity: 'higher' },
};

// --- [MODELS] --------------------------------------------------------------------------

const GoogleBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        context: Schema.optionalKey(Schema.Struct({ date: Schema.optionalKey(Schema.String), num_cpus: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))) })),
        benchmarks: Schema.Array(
            Schema.StructWithRest(
                Schema.Struct({
                    name: Schema.NonEmptyString,
                    run_name: Schema.optionalKey(Schema.NonEmptyString),
                    run_type: Schema.optionalKey(Schema.Literals(['iteration', 'aggregate'])),
                    time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
                    error_occurred: Schema.optionalKey(Schema.Boolean),
                    error_message: Schema.optionalKey(Schema.String),
                    skipped: Schema.optionalKey(Schema.Boolean),
                    skip_message: Schema.optionalKey(Schema.String),
                }),
                [Schema.Record(Schema.String, Schema.Unknown)],
            ),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const seriesOf = (metric: string) => {
    const suffix = /(?<!_per)_(?<unit>[a-z]+)$/u.exec(metric)?.groups?.['unit'];
    return { polarity: Suite.inferPolarity(metric), budget: /(?:^|_)instructions(?:_|$)/u.test(metric) ? 'instructions' : 'latency', ...(suffix !== undefined && METRICS[suffix]), ...METRICS[metric] } as const;
};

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
                            const reported = Array.groupBy(
                                rows.flatMap(({ time_unit = 'ns', ...row }) => Record.toEntries(Record.filterMap(row, (value, key) => (Schema.is(Schema.Finite)(value) && !RUN_FIELDS.has(key) ? Result.succeed(key === 'cpu_time' || key === 'real_time' ? value * TIME_UNIT_NS[time_unit] : value) : Result.failVoid)))),
                                ([metric]) => metric,
                            );
                            const metrics = Record.map(reported, (series, metric) => ({ ...seriesOf(metric), samples: Array.map(series, ([, value]) => value) }));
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
