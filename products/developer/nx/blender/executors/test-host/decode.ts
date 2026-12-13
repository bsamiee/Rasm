import { arch, platform } from 'node:process';
import { Pytest } from '@rasm/nx/benchmark/pytest';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Record, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SESSION_METRICS = {
    ru_maxrss_bytes: { unit: 'bytes', budget: 'ceiling' },
    undo_memory_bytes: { unit: 'bytes', budget: 'ceiling' },
    phys_footprint_bytes: { unit: 'bytes', budget: 'ceiling' },
    interval_max_phys_footprint_bytes: { unit: 'bytes', budget: 'ceiling' },
    instructions: { budget: 'instructions', sampling: 'context' },
    pcore_ratio: { polarity: 'higher', budget: 'latency', sampling: 'context' },
    energy_nj: { unit: 'nJ', budget: 'ceiling', sampling: 'context' },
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

const metricSeries = <K extends string, S extends object>(rows: readonly Partial<Record.ReadonlyRecord<NoInfer<K>, number | null>>[], metrics: Record.ReadonlyRecord<K, S>) =>
    Record.fromEntries(
        Array.filterMap(Record.toEntries(metrics), ([key, spec]) => {
            const samples = rows.flatMap((row) => Array.fromNullishOr(row[key]));
            return Array.isReadonlyArrayNonEmpty(samples) ? Result.succeed([key, { samples, ...spec }] as const) : Result.failVoid;
        }),
    );

const decodeBlenderBenchmark = Effect.fnUntraced(function* ({ benchmarkText, verdictText, metricsText, suiteName, subject, gpu }: { readonly benchmarkText: string; readonly verdictText: string; readonly metricsText?: string; readonly suiteName: string; readonly subject: string; readonly gpu?: string }) {
    const [measured, verdict, metrics] = yield* Effect.all([Pytest.decode(benchmarkText, suiteName, subject), NxWorkspace.decode(SessionVerdictJson, subject)(verdictText), Option.fromUndefinedOr(metricsText).pipe(Option.map(NxWorkspace.decode(MetricsJson, subject)), Effect.transposeOption)]);
    const sessionMetrics = {
        ...metricSeries([verdict], SESSION_METRICS),
        ...Record.mapEntries(metricSeries(Option.match(metrics, { onNone: Array.empty, onSome: (value) => value.cycles_log }), CYCLES_METRICS), (series, key) => [`cycles_${key}`, series]),
    };
    return yield* NxWorkspace.decode(
        Suite,
        subject,
    )({
        ecosystem: 'blender',
        suite: suiteName,
        host: {
            platform,
            arch,
            ...measured.host,
            ...(gpu !== undefined && { gpu }),
            ...(Predicate.isNotNullish(verdict.pcore_ratio) && { pCoreRatio: verdict.pcore_ratio }),
            toolchain: [verdict.blender_version, verdict.blender_build_hash, ...Array.fromNullishOr(measured.host?.toolchain)].join('-'),
        },
        benchmarks: [...measured.benchmarks, ...(Record.isEmptyRecord(sessionMetrics) ? [] : [{ name: '__session__', metrics: sessionMetrics }])],
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBlenderBenchmark };
