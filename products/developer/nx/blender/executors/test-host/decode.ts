import { arch, platform } from 'node:process';
import { Pytest } from '@rasm/nx/benchmark/pytest';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Option, Predicate, Record, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SESSION_METRICS = {
    ru_maxrss_bytes: { unit: 'bytes', budget: 'ceiling' },
    undo_memory_bytes: { unit: 'bytes', budget: 'ceiling' },
    phys_footprint_bytes: { unit: 'bytes', budget: 'ceiling' },
    interval_max_phys_footprint_bytes: { unit: 'bytes', budget: 'ceiling' },
    instructions: { budget: 'instructions' },
    pcore_ratio: { polarity: 'higher', budget: 'latency' },
    energy_nj: { unit: 'nJ', budget: 'ceiling' },
} as const;
const CYCLES_METRICS = {
    render_time_no_sync_s: { unit: 's', budget: 'latency' },
    avg_time_per_sample_s: { unit: 's', budget: 'latency' },
    total_time_s: { unit: 's', budget: 'latency' },
    sync_time_s: { unit: 's', budget: 'latency' },
    peak_bytes: { unit: 'bytes', budget: 'ceiling' },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Counter = Schema.NullOr(NonNegative).pipe(Schema.optionalKey);
const SessionVerdictJson = Schema.fromJsonString(
    Schema.Struct({
        ...Record.map(SESSION_METRICS, () => Counter),
        pcore_ratio: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).pipe(Schema.NullOr, Schema.optionalKey),
        blender_version: Schema.NonEmptyString,
        blender_build_hash: Schema.NonEmptyString,
    }),
);
const MetricsJson = Schema.fromJsonString(Schema.Struct({ cycles_log: Schema.Array(Schema.Struct(Record.map(CYCLES_METRICS, () => Counter))) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const metricSeries = <S extends object>(rows: readonly Record.ReadonlyRecord<string, number | null | undefined>[], metrics: Record.ReadonlyRecord<string, S>) =>
    Record.fromEntries(
        Array.filterMap(Record.toEntries(metrics), ([key, spec]) => {
            const samples = rows.flatMap((row) => Array.fromNullishOr(row[key]));
            return Array.isReadonlyArrayNonEmpty(samples) ? Result.succeed([key, { samples, ...spec }] as const) : Result.failVoid;
        }),
    );

const decodeBlenderBenchmark = Effect.fnUntraced(function* ({ benchmarkText, verdictText, metricsText, suiteName, subject, gpu }: { readonly benchmarkText: string; readonly verdictText: string; readonly metricsText?: string; readonly suiteName: string; readonly subject: string; readonly gpu?: string }) {
    const undecodable = NxError.from({ _tag: 'Undecodable', files: [subject] }, subject);
    const [entries, verdict, metrics] = yield* Effect.all([
        Pytest.entries(benchmarkText, subject),
        Schema.decodeEffect(SessionVerdictJson)(verdictText).pipe(Effect.mapError(undecodable)),
        Option.fromUndefinedOr(metricsText).pipe(Option.map(Schema.decodeEffect(MetricsJson)), Effect.transposeOption, Effect.mapError(undecodable)),
    ]);
    const sessionMetrics = {
        ...metricSeries([verdict], SESSION_METRICS),
        ...Record.mapEntries(metricSeries(Option.match(metrics, { onNone: Array.empty, onSome: (value) => value.cycles_log }), CYCLES_METRICS), (series, key) => [`cycles_${key}`, series]),
    };
    return yield* Schema.decodeEffect(Suite)({
        ecosystem: 'blender',
        suite: suiteName,
        host: {
            platform,
            arch,
            ...(gpu !== undefined && { gpu }),
            ...(Predicate.isNotNullish(verdict.pcore_ratio) && { pCoreRatio: verdict.pcore_ratio }),
            runtimeFlags: [`blender_version=${verdict.blender_version}`, `blender_build_hash=${verdict.blender_build_hash}`],
        },
        benchmarks: [...entries, ...(Record.isEmptyRecord(sessionMetrics) ? [] : [{ name: '__session__', metrics: sessionMetrics }])],
    }).pipe(Effect.mapError(undecodable));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBlenderBenchmark };
