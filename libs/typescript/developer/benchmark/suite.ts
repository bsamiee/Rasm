import { Array, Effect, Formatter, Number, Option, Record, Result, Schema, String, Struct } from 'effect';
import { BenchmarkError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS: Record.ReadonlyRecord<string, number> = { ns: 1, us: 1e3, µs: 1e3, μs: 1e3, ms: 1e6, s: 1e9 };
const HIGHER_TOKENS = new Set(['throughput', 'bandwidth', 'bw', 'gflops', 'tflops', 'gbps', 'mbps', 'kbps', 'tbps', 'bps', 'fps', 'ipc', 'ops', 'qps', 'rps']);
const FAULT_TOKENS = new Set(['error', 'errors', 'exception', 'exceptions', 'alloc', 'allocs', 'allocation', 'allocations', 'fault', 'faults', 'miss', 'misses', 'drop', 'drops', 'gc', 'leak', 'leaks', 'contention']);

// --- [MODELS] --------------------------------------------------------------------------

const MetricPolarity = Schema.Literals(['lower', 'higher']);
const Host = Schema.Struct({
    ...Struct.Record(['platform', 'arch'] as const, Schema.NonEmptyString),
    ...Struct.Record(['gpu', 'toolchain', 'isaFeatures', 'nodeVersion', 'v8Version'] as const, Schema.optionalKey(Schema.NonEmptyString)),
    ...Struct.Record(['cpuModel', 'commit', 'capturedAt'] as const, Schema.optionalKey(Schema.String)),
    cpuCores: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    pCoreRatio: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
    runtimeFlags: Schema.String.pipe(Schema.Array, Schema.optionalKey),
});
const MetricSeries = Schema.Struct({
    samples: Schema.NonEmptyArray(Schema.Finite),
    rounds: Schema.Finite.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray, Schema.optionalKey),
    unit: Schema.optionalKey(Schema.NonEmptyString),
    sampling: Schema.optionalKey(Schema.Literals(['exact', 'sampled', 'context'])),
    polarity: MetricPolarity.pipe(Schema.withDecodingDefaultKey(Effect.succeed('lower' as const)), Schema.withConstructorDefault(Effect.succeed('lower' as const))),
    budget: Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('latency' as const)), Schema.withConstructorDefault(Effect.succeed('latency' as const))),
}).check(
    Schema.makeFilter(({ samples, rounds, sampling }) => {
        const pooled = rounds?.flat() ?? samples;
        return (pooled.length === samples.length && pooled.every((value, index) => value === samples[index]) && (sampling !== 'exact' || samples.every((value) => value === samples[0]))) || 'Round samples must match the pooled series and exact samples must agree';
    }),
);
const Entry = Schema.Struct({ name: Schema.NonEmptyString, metrics: Schema.Record(Schema.String, MetricSeries), ...Struct.Record(['error', 'skipReason', 'digest'] as const, Schema.optionalKey(Schema.String)), skipped: Schema.optionalKey(Schema.Boolean) });

class Suite extends Schema.Class<Suite, { readonly brand: unique symbol }>('Suite')({
    schemaVersion: Schema.tag(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1))),
    ecosystem: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    host: Schema.optionalKey(Host),
    benchmarks: Schema.Array(Entry).check(Schema.makeFilter((entries) => Array.match(Record.keys(Record.filter(Array.groupBy(entries, Struct.get('name')), ({ length }) => length > 1)), { onEmpty: () => true, onNonEmpty: (repeated) => `Benchmark names repeat: ${repeated.join(', ')}` }))),
}) {
    static readonly inferPolarity = (metric: string): typeof MetricPolarity.Type => {
        const tokens = String.noCase(metric).split(' ');
        return !tokens.some((token) => FAULT_TOKENS.has(token)) && (tokens.some((token) => HIGHER_TOKENS.has(token)) || Array.window(tokens, 2).some(([left, right]) => HIGHER_TOKENS.has(`${left}${right}`) || (left === 'per' && (right === 'second' || right === 'sec')))) ? 'higher' : 'lower';
    };

    static readonly isTiming = (metric: string, series: Pick<Suite['benchmarks'][number]['metrics'][string], 'unit'>): boolean => Option.isSome(scaleOf(series)) || /(?:^|_)(?:cycles|energy_nj|ns)$/v.test(metric);
    static readonly Json = Schema.fromJsonString(Suite);

    static readonly merge = (rounds: Array.NonEmptyReadonlyArray<Suite>): Effect.Effect<Suite, BenchmarkError> => {
        const first = Array.headNonEmpty(rounds);
        const placement = rounds.flatMap(({ host }) => Array.fromNullishOr(host?.pCoreRatio));
        const [merged, divergent] = Array.partition(Record.values(Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name'))), (entries) => {
            const [head] = entries;
            return Array.findFirst(entries, isErrored).pipe(
                Option.orElse(() =>
                    Option.gen(function* () {
                        yield* Option.liftPredicate(entries, (held) => held.length === rounds.length && held.every(({ digest }) => digest === head.digest));
                        const readings = Array.groupBy(
                            entries.flatMap(({ metrics }) => Record.toEntries(metrics)),
                            ([metric]) => metric,
                        );
                        const metrics = yield* Option.all(
                            Record.map(readings, (column) => {
                                const [[, series]] = column;
                                return Option.liftPredicate(column, (held) => held.length === entries.length && held.every(([, value]) => value.unit === series.unit && sameSeries(series, value) && (series.sampling !== 'exact' || value.samples[0] === series.samples[0]))).pipe(
                                    Option.map((held) => {
                                        const pooled = Array.flatMap(held, ([, value]) => roundsOf(value));
                                        return { ...series, samples: Array.flatten(pooled), rounds: pooled };
                                    }),
                                );
                            }),
                        );
                        return { ...head, metrics };
                    }),
                ),
                Result.fromOption(() => head.name),
            );
        });
        return Array.match([...divergent, ...rounds.flatMap((round) => (sameSuite(first, round) ? [] : [`${round.ecosystem}/${round.suite}`]))], {
            onNonEmpty: (findings) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmark coverage, digest, or metric metadata changed between rounds', findings }, first.suite)),
            onEmpty: () => Effect.succeed(new Suite({ ...first, ...(first.host !== undefined && Array.isReadonlyArrayNonEmpty(placement) && { host: { ...first.host, pCoreRatio: Array.min(placement, Number.Order) } }), benchmarks: merged })),
        });
    };

    erroredEntries() {
        return this.benchmarks.filter(isErrored).map(({ name, error, skipped, skipReason }) => ({ benchmark: name, message: error ?? skipReason ?? (skipped === true ? 'benchmark was skipped' : 'benchmark recorded no metrics') }));
    }

    comparable(): Suite {
        return new Suite({ ...this, benchmarks: this.#comparableEntries() });
    }

    align(candidate: Suite) {
        const candMap = validEntries(candidate.benchmarks);
        const baseSel = validEntries(this.#comparableEntries());
        const candSel = validEntries(candidate.#comparableEntries());
        const [paired, rejected] = Array.partition(
            Record.toEntries(baseSel).flatMap(([benchmark, baseEntry]) =>
                Option.toArray(Record.get(candMap, benchmark)).flatMap((entry) => Record.toEntries(baseEntry.metrics).map(([metric, baseline]) => ({ benchmark, metric, baseline, observed: entry.metrics[metric], sameWorkload: baseEntry.digest === entry.digest }))),
            ),
            ({ benchmark, metric, baseline, observed, sameWorkload }) =>
                Result.fromNullishOr(observed, () => ({ benchmark, metric })).pipe(
                    Result.flatMap((reading) => {
                        const conflict = Array.findFirst(
                            [
                                [sameWorkload, 'workload digest differs'],
                                [sameSeries(baseline, reading), 'unit, polarity, budget, or sampling differs'],
                                [metric !== 'instructions' || this.host?.isaFeatures === candidate.host?.isaFeatures, 'ISA features differ'],
                            ] as const,
                            ([ok]) => !ok,
                        );
                        return Option.match(conflict, {
                            onSome: ([, reason]) => Result.fail(`${benchmark} [${metric}]: ${reason}`),
                            onNone: () => {
                                const scales = Option.all([scaleOf(baseline), scaleOf(reading)]);
                                const [base, cand] = Option.getOrElse(scales, () => [1, 1]);
                                return Result.succeed({ benchmark, metric, baseline, candidate: reading, unit: Option.isSome(scales) ? 'ns' : baseline.unit, baseRounds: roundsOf(baseline, base), candRounds: roundsOf(reading, cand) });
                            },
                        });
                    }),
                ),
        );
        const [incompatible, missingMetrics] = Array.partition(rejected, (reason) => (typeof reason === 'string' ? Result.succeed(reason) : Result.fail(reason)));
        return {
            missingBenchmarks: Array.difference(Record.keys(baseSel), Record.keys(candMap)),
            addedBenchmarks: Array.difference(Record.keys(candSel), Record.keys(baseSel)),
            missingMetrics,
            addedMetrics: Record.toEntries(candSel).flatMap(([benchmark, { metrics }]) => Option.match(Record.get(baseSel, benchmark), { onNone: () => [], onSome: (entry) => Array.difference(Record.keys(metrics), Record.keys(entry.metrics)).map((metric) => ({ benchmark, metric })) })),
            incompatible: [...(sameSuite(this, candidate) ? [] : ['suite, ecosystem, host, or toolchain differs']), ...incompatible],
            paired,
        };
    }

    encode(): string {
        return `${Formatter.formatJson(encodeSuite(this), { space: 4 })}\n`;
    }

    #comparableEntries() {
        return this.benchmarks.flatMap((entry) => {
            const metrics = Record.filter(entry.metrics, (series, metric) => series.sampling !== 'context' && !/(?:^|_)(?:(?:per_)?second|per_sec|ratio|throughput)$/v.test(metric) && !/\/(?:s|sec|second)$/v.test(series.unit ?? ''));
            return Record.isEmptyReadonlyRecord(metrics) ? [] : [{ ...entry, metrics }];
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isErrored = ({ error, skipped, skipReason, metrics }: Suite['benchmarks'][number]): boolean => error !== undefined || skipped === true || skipReason !== undefined || Record.isEmptyReadonlyRecord(metrics);
const validEntries = (entries: Suite['benchmarks']) =>
    Record.fromIterableBy(
        entries.filter((entry) => !isErrored(entry)),
        Struct.get('name'),
    );
const scaleOf = (series: { readonly unit?: string }) => Option.fromUndefinedOr(series.unit).pipe(Option.flatMap((unit) => Record.get(TIME_UNIT_NS, unit)));
const sameSeries = (left: Suite['benchmarks'][number]['metrics'][string], right: Suite['benchmarks'][number]['metrics'][string]): boolean =>
    left.polarity === right.polarity && left.budget === right.budget && (left.sampling ?? 'sampled') === (right.sampling ?? 'sampled') && (left.unit === right.unit || (Option.isSome(scaleOf(left)) && Option.isSome(scaleOf(right))));
const sameSuite = (left: Suite, right: Suite): boolean =>
    left.suite === right.suite &&
    left.ecosystem === right.ecosystem &&
    (left.host === undefined || right.host === undefined || (left.host.platform === right.host.platform && left.host.arch === right.host.arch && left.host.gpu === right.host.gpu && left.host.cpuCores === right.host.cpuCores && left.host.toolchain === right.host.toolchain));
const roundsOf = ({ rounds, samples }: Suite['benchmarks'][number]['metrics'][string], scale = 1) => {
    const grouped = rounds ?? Array.make(samples);
    return scale === 1 ? grouped : Array.map(grouped, (round) => Array.map(round, (value) => value * scale));
};
const encodeSuite = Schema.encodeSync(Suite);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suite };
