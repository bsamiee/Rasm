import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Array, Effect, FileSystem, Formatter, Match, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { NxError } from '#/errors';
import { NxWorkspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS: Record.ReadonlyRecord<string, number> = { ns: 1, us: 1e3, µs: 1e3, μs: 1e3, ms: 1e6, s: 1e9 };
const HIGHER_TOKENS = new Set(['throughput', 'bandwidth', 'bw', 'gflops', 'tflops', 'gbps', 'mbps', 'kbps', 'tbps', 'bps', 'fps', 'ipc', 'ops', 'qps', 'rps']);
const FAULT_TOKENS = new Set(['error', 'errors', 'exception', 'exceptions', 'alloc', 'allocs', 'allocation', 'allocations', 'fault', 'faults', 'miss', 'misses', 'drop', 'drops', 'gc', 'leak', 'leaks', 'contention']);

// --- [MODELS] --------------------------------------------------------------------------

const MetricPolarity = Schema.Literals(['lower', 'higher']);

class Suite extends Schema.Class<Suite, { readonly brand: unique symbol }>('Suite')({
    schemaVersion: Schema.Literal(1).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1 as const))),
    ecosystem: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    host: Schema.optionalKey(
        Schema.Struct({
            platform: Schema.NonEmptyString,
            arch: Schema.NonEmptyString,
            gpu: Schema.optionalKey(Schema.NonEmptyString),
            cpuModel: Schema.optionalKey(Schema.String),
            toolchain: Schema.optionalKey(Schema.NonEmptyString),
            isaFeatures: Schema.optionalKey(Schema.NonEmptyString),
            cpuCores: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
            timerOverheadNs: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))),
            pCoreRatio: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
            runtimeFlags: Schema.String.pipe(Schema.Array, Schema.optionalKey),
            nodeVersion: Schema.optionalKey(Schema.NonEmptyString),
            v8Version: Schema.optionalKey(Schema.NonEmptyString),
            commit: Schema.optionalKey(Schema.String),
            capturedAt: Schema.optionalKey(Schema.String),
        }),
    ),
    benchmarks: Schema.Array(
        Schema.Struct({
            name: Schema.NonEmptyString,
            metrics: Schema.Record(
                Schema.String,
                Schema.Struct({
                    samples: Schema.NonEmptyArray(Schema.Finite),
                    rounds: Schema.Finite.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray, Schema.optionalKey),
                    unit: Schema.optionalKey(Schema.NonEmptyString),
                    sampling: Schema.optionalKey(Schema.Literals(['exact', 'sampled', 'context'])),
                    polarity: MetricPolarity.pipe(Schema.withDecodingDefaultKey(Effect.succeed('lower')), Schema.withConstructorDefault(Effect.succeed('lower' as const))),
                    budget: Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('latency')), Schema.withConstructorDefault(Effect.succeed('latency' as const))),
                }).check(
                    Schema.makeFilter(({ samples, rounds, sampling }) => {
                        const pooled = rounds?.flat() ?? samples;
                        return (pooled.length === samples.length && pooled.every((value, index) => value === samples[index]) && (sampling !== 'exact' || samples.every((value) => value === samples[0]))) || 'Round samples must match the pooled series and exact samples must agree';
                    }),
                ),
            ),
            error: Schema.optionalKey(Schema.String),
            skipped: Schema.optionalKey(Schema.Boolean),
            skipReason: Schema.optionalKey(Schema.String),
            digest: Schema.optionalKey(Schema.String),
        }),
    ).check(
        Schema.makeFilter((entries) => {
            const repeated = Record.keys(Record.filter(Array.groupBy(entries, Struct.get('name')), ({ length }) => length > 1));
            return repeated.length === 0 || `Benchmark names repeat: ${repeated.join(', ')}`;
        }),
    ),
}) {
    // --- [PATHS]

    static readonly resolvePath = (options: { readonly directory: string; readonly ecosystem?: string; readonly suite: string; readonly platform?: string; readonly arch?: string; readonly gpu?: string; readonly cpuCores?: number; readonly toolchain?: string }): string =>
        join(
            options.directory,
            ...Array.fromNullishOr(options.ecosystem),
            [options.platform ?? platform, options.arch ?? arch, ...Array.fromNullishOr(options.cpuCores).map(globalThis.String), ...Array.fromNullishOr(options.gpu).map(identitySegment)].join('-'),
            ...Array.fromNullishOr(options.toolchain).map(identitySegment),
            `${options.suite}.json`,
        );

    // --- [SERIES]

    static readonly inferPolarity = (metric: string): typeof MetricPolarity.Type => {
        const tokens = (metric.match(/[A-Z]+(?=[A-Z][a-z]|[^A-Za-z]|$)|[A-Z]?[a-z]+|[0-9]+/gu) ?? []).map((token) => token.toLowerCase());
        return !tokens.some((token) => FAULT_TOKENS.has(token)) && (tokens.some((token) => HIGHER_TOKENS.has(token)) || Array.window(tokens, 2).some(([left, right]) => HIGHER_TOKENS.has(`${left}${right}`) || (left === 'per' && (right === 'second' || right === 'sec')))) ? 'higher' : 'lower';
    };

    static readonly isTiming = (metric: string, series: Pick<Suite['benchmarks'][number]['metrics'][string], 'unit'>): boolean => Option.isSome(scaleOf(series)) || /(?:^|_)(?:ns|cycles|energy_nj)$/u.test(metric);

    // --- [CODECS]

    static readonly Json = Schema.fromJsonString(Suite);

    static readonly read = (file: string) => NxWorkspace.decodeOptionalFile(Suite.Json, file);

    // --- [ROUNDS]

    static readonly merge = (rounds: Array.NonEmptyReadonlyArray<Suite>): Effect.Effect<Suite, NxError> => {
        const first = Array.headNonEmpty(rounds);
        const placement = rounds.flatMap(({ host }) => Array.fromNullishOr(host?.pCoreRatio));
        const grouped = Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name'));
        const divergent = Record.keys(
            Record.filter(grouped, (entries) => {
                const head = Array.headNonEmpty(entries);
                const required = Record.toEntries(head.metrics);
                return (
                    entries.length !== rounds.length ||
                    entries.some(
                        ({ digest, metrics }) =>
                            digest !== head.digest ||
                            Record.keys(metrics).length !== required.length ||
                            required.some(([metric, series]) => !Option.exists(Record.get(metrics, metric), (held) => held.unit === series.unit && sameSeries(held, series) && (series.sampling !== 'exact' || held.samples.every((value) => value === series.samples[0])))),
                    )
                );
            }),
        );
        return Array.match([...divergent, ...rounds.flatMap((round) => (sameSuite(first, round) ? [] : [`${round.ecosystem}/${round.suite}`]))], {
            onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'benchmark coverage, digest, or metric metadata changed between rounds', findings }, first.suite)),
            onEmpty: () =>
                Effect.succeed(
                    new Suite({
                        ...first,
                        ...(first.host !== undefined && Array.isReadonlyArrayNonEmpty(placement) && { host: { ...first.host, pCoreRatio: Array.min(placement, Number.Order) } }),
                        benchmarks: Record.values(grouped).map((entries) => {
                            const head = Array.headNonEmpty(entries);
                            return {
                                ...head,
                                metrics: Record.map(head.metrics, (series, metric) => {
                                    const pooled = Array.flatMap(entries, ({ metrics }) => metrics[metric]?.rounds ?? [metrics[metric]?.samples ?? series.samples]);
                                    return { ...series, samples: Array.flatten(pooled), rounds: pooled };
                                }),
                            };
                        }),
                    }),
                ),
        });
    };

    // --- [OPERATIONS]

    erroredEntries() {
        return this.benchmarks.filter(isErrored).map(({ name, error, skipped, skipReason }) => ({ benchmark: name, message: error ?? skipReason ?? (skipped === true ? 'benchmark was skipped' : 'benchmark recorded no metrics') }));
    }

    forGate(mode: 'stored' | 'paired'): Suite {
        return new Suite({
            ...this,
            benchmarks: this.benchmarks.flatMap((entry) => {
                const metrics = Record.filter(entry.metrics, (series, metric) => series.sampling !== 'context' && Suite.isTiming(metric, series) === (mode === 'paired') && !/(?:^|_)(?:throughput|(?:per_)?second|per_sec|ratio)$/u.test(metric) && !/\/(?:s|sec|second)$/u.test(series.unit ?? ''));
                return Record.isEmptyReadonlyRecord(metrics) ? [] : [{ ...entry, metrics }];
            }),
        });
    }

    align(candidate: Suite, mode?: 'stored' | 'paired') {
        const baseMap = validEntries(this);
        const candMap = validEntries(candidate);
        const baseSelection = mode === undefined ? baseMap : validEntries(this.forGate(mode));
        const candSelection = mode === undefined ? candMap : validEntries(candidate.forGate(mode));
        const metricPairs = Record.toEntries(baseSelection).flatMap(([benchmark, baseEntry]) => {
            const candEntry = Record.get(candMap, benchmark);
            return Option.match(candEntry, {
                onNone: () => [],
                onSome: (entry) =>
                    Record.toEntries(baseEntry.metrics).map(([metric, baseline]) => ({
                        benchmark,
                        metric,
                        baseline,
                        candidate: Option.getOrUndefined(Record.get(entry.metrics, metric)),
                        sameWorkload: baseEntry.digest === entry.digest,
                    })),
            });
        });
        const [present, missingMetrics] = Array.partition(metricPairs, ({ benchmark, metric, baseline, candidate: candSeries, sameWorkload }) => (candSeries === undefined ? Result.fail({ benchmark, metric }) : Result.succeed({ benchmark, metric, baseline, candidate: candSeries, sameWorkload })));
        const [compatible, incompatible] = Array.partition(present, (pair) => {
            const { benchmark, metric, baseline, candidate: candSeries, sameWorkload } = pair;
            const finding = Match.value({ sameWorkload, comparable: sameSeries(baseline, candSeries), sameIsa: this.host?.isaFeatures === candidate.host?.isaFeatures, metric }).pipe(
                Match.when({ sameWorkload: false }, () => 'workload digest differs'),
                Match.when({ comparable: false }, () => 'unit, polarity, budget, or sampling differs'),
                Match.when({ sameIsa: false, metric: 'instructions' }, () => 'ISA features differ'),
                Match.orElse(() => undefined),
            );
            return finding === undefined ? Result.succeed(pair) : Result.fail(`${benchmark} [${metric}]: ${finding}`);
        });
        const paired = compatible.map(({ benchmark, metric, baseline, candidate: candSeries }) => {
            const baseScale = scaleOf(baseline);
            const candScale = scaleOf(candSeries);
            return {
                benchmark,
                metric,
                baseline,
                candidate: candSeries,
                ...Option.all({
                    base: baseScale,
                    cand: candScale,
                }).pipe(
                    Option.match({
                        onNone: () => ({ unit: baseline.unit, baseRounds: roundsOf(baseline), candRounds: roundsOf(candSeries) }),
                        onSome: ({ base, cand }) => ({ unit: 'ns', baseRounds: roundsOf(baseline, base), candRounds: roundsOf(candSeries, cand) }),
                    }),
                ),
            };
        });
        return {
            missingBenchmarks: Array.difference(Record.keys(baseSelection), Record.keys(candMap)),
            addedBenchmarks: Array.difference(Record.keys(candSelection), Record.keys(baseSelection)),
            missingMetrics,
            addedMetrics: Record.toEntries(candSelection).flatMap(([benchmark, { metrics }]) => Option.match(Record.get(baseSelection, benchmark), { onNone: () => [], onSome: (entry) => Array.difference(Record.keys(metrics), Record.keys(entry.metrics)).map((metric) => ({ benchmark, metric })) })),
            incompatible: [...(sameSuite(this, candidate) ? [] : ['suite, ecosystem, host, or toolchain differs']), ...incompatible],
            paired,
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

const identitySegment = (text: string): string => encodeURIComponent(text).replaceAll('.', '%2E');

const sameSeries = (left: Suite['benchmarks'][number]['metrics'][string], right: Suite['benchmarks'][number]['metrics'][string]): boolean =>
    left.polarity === right.polarity && left.budget === right.budget && (left.sampling ?? 'sampled') === (right.sampling ?? 'sampled') && (left.unit === right.unit || (Option.isSome(scaleOf(left)) && Option.isSome(scaleOf(right))));

const sameSuite = (left: Suite, right: Suite): boolean =>
    left.suite === right.suite &&
    left.ecosystem === right.ecosystem &&
    (left.host === undefined || right.host === undefined || (left.host.platform === right.host.platform && left.host.arch === right.host.arch && left.host.gpu === right.host.gpu && left.host.cpuCores === right.host.cpuCores && left.host.toolchain === right.host.toolchain));

const roundsOf = (series: Suite['benchmarks'][number]['metrics'][string], scale = 1) => (series.rounds ?? [series.samples]).map((round) => (scale === 1 ? round : round.map((value) => value * scale)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suite };
