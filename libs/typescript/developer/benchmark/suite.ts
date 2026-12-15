import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Array, Effect, FileSystem, Formatter, Number, Option, Record, Result, Schema, String, Struct } from 'effect';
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
    timerOverheadNs: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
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
    Schema.makeFilter(
        ({ samples, rounds, sampling }) =>
            ((rounds?.flat() ?? samples).every((value, index) => value === samples[index]) && (rounds?.flat().length ?? samples.length) === samples.length && (sampling !== 'exact' || samples.every((value) => value === samples[0]))) || 'Round samples must match the pooled series and exact samples must agree',
    ),
);
const Entry = Schema.Struct({ name: Schema.NonEmptyString, metrics: Schema.Record(Schema.String, MetricSeries), ...Struct.Record(['error', 'skipReason', 'digest'] as const, Schema.optionalKey(Schema.String)), skipped: Schema.optionalKey(Schema.Boolean) });

class Suite extends Schema.Class<Suite, { readonly brand: unique symbol }>('Suite')({
    schemaVersion: Schema.tag(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1))),
    ecosystem: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    host: Schema.optionalKey(Host),
    benchmarks: Schema.Array(Entry).check(Schema.makeFilter((entries) => Array.match(Record.keys(Record.filter(Array.groupBy(entries, Struct.get('name')), ({ length }) => length > 1)), { onEmpty: () => true, onNonEmpty: (repeated) => `Benchmark names repeat: ${repeated.join(', ')}` }))),
}) {
    static readonly resolvePath = (o: { readonly directory: string; readonly ecosystem?: string; readonly suite: string; readonly platform?: string; readonly arch?: string; readonly gpu?: string; readonly cpuCores?: number; readonly toolchain?: string }): string =>
        join(o.directory, ...Array.fromNullishOr(o.ecosystem), [o.platform ?? platform, o.arch ?? arch, ...Array.fromNullishOr(o.cpuCores).map(globalThis.String), ...Array.fromNullishOr(o.gpu).map(segment)].join('-'), ...Array.fromNullishOr(o.toolchain).map(segment), `${o.suite}.json`);

    static readonly inferPolarity = (metric: string): typeof MetricPolarity.Type => {
        const tokens = String.noCase(metric).split(' ');
        return !tokens.some((token) => FAULT_TOKENS.has(token)) && (tokens.some((token) => HIGHER_TOKENS.has(token)) || Array.window(tokens, 2).some(([left, right]) => HIGHER_TOKENS.has(`${left}${right}`) || (left === 'per' && (right === 'second' || right === 'sec')))) ? 'higher' : 'lower';
    };

    static readonly isTiming = (metric: string, series: Pick<Suite['benchmarks'][number]['metrics'][string], 'unit'>): boolean => Option.isSome(scaleOf(series)) || /(?:^|_)(?:cycles|energy_nj|ns)$/v.test(metric);
    static readonly Json = Schema.fromJsonString(Suite);
    static readonly read = (file: string) => BenchmarkError.readOptional(Suite.Json, file);

    static readonly merge = (rounds: Array.NonEmptyReadonlyArray<Suite>): Effect.Effect<Suite, BenchmarkError> => {
        const first = Array.headNonEmpty(rounds);
        const placement = rounds.flatMap(({ host }) => Array.fromNullishOr(host?.pCoreRatio));
        const [merged, divergent] = Array.partition(Record.toEntries(Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name'))), ([name, entries]) => {
            const head = Array.headNonEmpty(entries);
            const required = Record.toEntries(head.metrics);
            const ok =
                entries.length === rounds.length &&
                entries.every(({ digest, metrics }) => digest === head.digest && Record.keys(metrics).length === required.length && required.every(([m, s]) => Option.exists(Record.get(metrics, m), (h) => h.unit === s.unit && sameSeries(h, s) && (s.sampling !== 'exact' || h.samples.every((v) => v === s.samples[0])))));
            const metrics = Record.map(head.metrics, (series, metric) => {
                const pooled = Array.flatMap(entries, ({ metrics: m }) => m[metric]?.rounds ?? [m[metric]?.samples ?? series.samples]);
                return { ...series, samples: Array.flatten(pooled), rounds: pooled };
            });
            return ok ? Result.succeed({ ...head, metrics }) : Result.fail(name);
        });
        return Array.match([...divergent, ...rounds.flatMap((round) => (sameSuite(first, round) ? [] : [`${round.ecosystem}/${round.suite}`]))], {
            onNonEmpty: (findings) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmark coverage, digest, or metric metadata changed between rounds', findings }, first.suite)),
            onEmpty: () => Effect.succeed(new Suite({ ...first, ...(first.host !== undefined && Array.isReadonlyArrayNonEmpty(placement) && { host: { ...first.host, pCoreRatio: Array.min(placement, Number.Order) } }), benchmarks: merged })),
        });
    };

    erroredEntries() {
        return this.benchmarks.filter(isErrored).map(({ name, error, skipped, skipReason }) => ({ benchmark: name, message: error ?? skipReason ?? (skipped === true ? 'benchmark was skipped' : 'benchmark recorded no metrics') }));
    }

    forGate(mode: 'stored' | 'paired'): Suite {
        return new Suite({
            ...this,
            benchmarks: this.benchmarks.flatMap((entry) => {
                const metrics = Record.filter(entry.metrics, (series, metric) => series.sampling !== 'context' && Suite.isTiming(metric, series) === (mode === 'paired') && !/(?:^|_)(?:(?:per_)?second|per_sec|ratio|throughput)$/v.test(metric) && !/\/(?:s|sec|second)$/v.test(series.unit ?? ''));
                return Record.isEmptyReadonlyRecord(metrics) ? [] : [{ ...entry, metrics }];
            }),
        });
    }

    align(candidate: Suite, mode?: 'stored' | 'paired') {
        const baseMap = validEntries(this);
        const candMap = validEntries(candidate);
        const [baseSel, candSel] = mode === undefined ? [baseMap, candMap] : [validEntries(this.forGate(mode)), validEntries(candidate.forGate(mode))];
        const [present, missingMetrics] = Array.partition(
            Record.toEntries(baseSel).flatMap(([benchmark, baseEntry]) =>
                Option.match(Record.get(candMap, benchmark), { onNone: () => [], onSome: (entry) => Record.toEntries(baseEntry.metrics).map(([metric, baseline]) => ({ benchmark, metric, baseline, candidate: entry.metrics[metric], sameWorkload: baseEntry.digest === entry.digest })) }),
            ),
            ({ candidate: candSeries, ...row }) => (candSeries === undefined ? Result.fail({ benchmark: row.benchmark, metric: row.metric }) : Result.succeed({ ...row, candidate: candSeries })),
        );
        const [compatible, incompatible] = Array.partition(present, (pair) =>
            Option.match(
                Array.findFirst(
                    [
                        [pair.sameWorkload, 'workload digest differs'],
                        [sameSeries(pair.baseline, pair.candidate), 'unit, polarity, budget, or sampling differs'],
                        [pair.metric !== 'instructions' || this.host?.isaFeatures === candidate.host?.isaFeatures, 'ISA features differ'],
                    ] as const,
                    ([ok]) => !ok,
                ),
                { onNone: () => Result.succeed(pair), onSome: ([, reason]) => Result.fail(`${pair.benchmark} [${pair.metric}]: ${reason}`) },
            ),
        );
        return {
            missingBenchmarks: Array.difference(Record.keys(baseSel), Record.keys(candMap)),
            addedBenchmarks: Array.difference(Record.keys(candSel), Record.keys(baseSel)),
            missingMetrics,
            addedMetrics: Record.toEntries(candSel).flatMap(([benchmark, { metrics }]) => Option.match(Record.get(baseSel, benchmark), { onNone: () => [], onSome: (entry) => Array.difference(Record.keys(metrics), Record.keys(entry.metrics)).map((metric) => ({ benchmark, metric })) })),
            incompatible: [...(sameSuite(this, candidate) ? [] : ['suite, ecosystem, host, or toolchain differs']), ...incompatible],
            paired: compatible.map(({ benchmark, metric, baseline, candidate: candSeries }) =>
                Option.match(Option.all({ base: scaleOf(baseline), cand: scaleOf(candSeries) }), {
                    onNone: () => ({ benchmark, metric, baseline, candidate: candSeries, unit: baseline.unit, baseRounds: roundsOf(baseline), candRounds: roundsOf(candSeries) }),
                    onSome: ({ base, cand }) => ({ benchmark, metric, baseline, candidate: candSeries, unit: 'ns', baseRounds: roundsOf(baseline, base), candRounds: roundsOf(candSeries, cand) }),
                }),
            ),
        };
    }

    encode(): string {
        return `${Formatter.formatJson(Schema.encodeSync(Suite)(this), { space: 4 })}\n`;
    }

    writeAtomic(filePath: string) {
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = dirname(filePath);
            yield* fs.makeDirectory(folder, { recursive: true });
            const staged = join(yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${basename(filePath)}-` }), basename(filePath));
            yield* fs.writeFileString(staged, this.encode());
            yield* fs.rename(staged, filePath);
        }).pipe(Effect.scoped);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isErrored = ({ error, skipped, skipReason, metrics }: Suite['benchmarks'][number]): boolean => error !== undefined || skipped === true || skipReason !== undefined || Record.isEmptyReadonlyRecord(metrics);
const validEntries = (suite: Suite) =>
    Record.fromIterableWith(
        suite.benchmarks.filter((entry) => !isErrored(entry)),
        (entry) => [entry.name, entry] as const,
    );
const scaleOf = (series: { readonly unit?: string }) => Option.fromUndefinedOr(series.unit).pipe(Option.flatMap((unit) => Record.get(TIME_UNIT_NS, unit)));
const segment = (text: string): string => encodeURIComponent(text).replaceAll('.', '%2E');
const sameSeries = (left: Suite['benchmarks'][number]['metrics'][string], right: Suite['benchmarks'][number]['metrics'][string]): boolean =>
    left.polarity === right.polarity && left.budget === right.budget && (left.sampling ?? 'sampled') === (right.sampling ?? 'sampled') && (left.unit === right.unit || (Option.isSome(scaleOf(left)) && Option.isSome(scaleOf(right))));
const sameSuite = (left: Suite, right: Suite): boolean =>
    left.suite === right.suite &&
    left.ecosystem === right.ecosystem &&
    (left.host === undefined || right.host === undefined || (left.host.platform === right.host.platform && left.host.arch === right.host.arch && left.host.gpu === right.host.gpu && left.host.cpuCores === right.host.cpuCores && left.host.toolchain === right.host.toolchain));
const roundsOf = (series: Suite['benchmarks'][number]['metrics'][string], scale = 1) => (series.rounds ?? [series.samples]).map((round) => (scale === 1 ? round : round.map((value) => value * scale)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suite };
