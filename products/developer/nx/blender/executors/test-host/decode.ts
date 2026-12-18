import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { Pytest } from '@rasm/benchmark/pytest';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, Predicate, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SESSION_METRICS = {
    ru_maxrss_bytes: { unit: 'bytes', budget: 'ceiling' },
    undo_memory_bytes: { unit: 'bytes', budget: 'ceiling' },
    phys_footprint_bytes: { unit: 'bytes', budget: 'ceiling' },
    instructions: { budget: 'instructions', sampling: 'context' },
    pcore_ratio: { polarity: 'higher', budget: 'latency', sampling: 'context' },
    energy_nj: { unit: 'nJ', budget: 'ceiling', sampling: 'context' },
} as const;
const RENDER_METRICS = { render_ns: { unit: 'ns', budget: 'latency' }, render_sample_ns: { unit: 'ns', budget: 'latency' }, render_peak_bytes: { unit: 'bytes', budget: 'ceiling' } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Counter = Schema.NullOr(NonNegative).pipe(Schema.optionalKey);
const SessionVerdictJson = Schema.fromJsonString(Schema.Struct({ ...Record.map(SESSION_METRICS, () => Counter), pcore_ratio: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).pipe(Schema.NullOr, Schema.optionalKey), blender_version: Schema.NonEmptyString, blender_build_hash: Schema.NonEmptyString }));
const decodeMetrics = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Struct({ render: Schema.Record(Schema.String, Schema.NonEmptyArray(Schema.Struct({ ...Record.map(RENDER_METRICS, () => Schema.NullOr(NonNegative)), render_ns: NonNegative }))) })), { onExcessProperty: 'error' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const metricSeries = <K extends string, S extends object>(rows: readonly Partial<Record.ReadonlyRecord<NoInfer<K>, number | null>>[], metrics: Record.ReadonlyRecord<K, S>) =>
    Record.fromEntries(
        Array.filterMap(Record.toEntries(metrics), ([key, spec]) => {
            const samples = rows.flatMap((row) => Array.fromNullishOr(row[key]));
            return Array.isReadonlyArrayNonEmpty(samples) ? Result.succeed([key, { samples, ...spec }] as const) : Result.failVoid;
        }),
    );

const decodeBlenderBenchmark = Effect.fnUntraced(function* ({ benchmarkText, verdictText, metricsText, suiteName, subject, gpu }: { readonly benchmarkText: string; readonly verdictText: string; readonly metricsText: string; readonly suiteName: string; readonly subject: string; readonly gpu?: string }) {
    const [measured, verdict, { render }] = yield* Effect.all([Pytest.decode(benchmarkText, suiteName, subject), BenchmarkError.decode(SessionVerdictJson, subject)(verdictText), decodeMetrics(metricsText).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Undecodable', files: [subject] }, subject)))]);
    const unmeasured = Array.difference(Record.keys(render), measured.benchmarks.map(Struct.get('name')));
    yield* Array.isReadonlyArrayNonEmpty(unmeasured) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmark report lacks cases Cycles rendered', findings: unmeasured }, subject)) : Effect.void;
    const sessionMetrics = metricSeries([verdict], SESSION_METRICS);
    return yield* BenchmarkError.decode(
        Suite,
        subject,
    )({
        ecosystem: 'blender',
        suite: suiteName,
        host: { platform, arch, ...measured.host, ...(gpu !== undefined && { gpu }), ...(Predicate.isNotNullish(verdict.pcore_ratio) && { pCoreRatio: verdict.pcore_ratio }), toolchain: [verdict.blender_version, verdict.blender_build_hash, ...Array.fromNullishOr(measured.host?.toolchain)].join('-') },
        benchmarks: [...measured.benchmarks.map((entry) => ({ ...entry, metrics: { ...entry.metrics, ...metricSeries(render[entry.name] ?? [], RENDER_METRICS) } })), ...(Record.isEmptyRecord(sessionMetrics) ? [] : [{ name: '__session__', metrics: sessionMetrics }])],
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBlenderBenchmark };
