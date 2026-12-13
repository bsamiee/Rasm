import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Array, Effect, FileSystem, Formatter, Option, Record, Result, Schema, String, Struct } from 'effect';
import { Sample } from '#/benchmark/sample';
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
                    polarity: MetricPolarity.pipe(Schema.withDecodingDefaultKey(Effect.succeed('lower')), Schema.withConstructorDefault(Effect.succeed('lower' as const))),
                    budget: Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('latency')), Schema.withConstructorDefault(Effect.succeed('latency' as const))),
                }).check(Schema.makeFilter(({ samples, rounds }) => rounds === undefined || (rounds.flat().length === samples.length && rounds.flat().every((value, index) => value === samples[index])) || 'Round samples must match the pooled series')),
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

    static readonly resolvePath = (options: { readonly directory: string; readonly ecosystem?: string; readonly suite: string; readonly platform?: string; readonly arch?: string; readonly gpu?: string }): string =>
        join(options.directory, ...Array.fromNullishOr(options.ecosystem).filter(String.isNonEmpty), [options.platform ?? platform, options.arch ?? arch, ...Array.fromNullishOr(options.gpu).filter(String.isNonEmpty)].join('-'), `${options.suite}.json`);

    // --- [SERIES]

    static readonly inferPolarity = (metric: string): typeof MetricPolarity.Type => {
        const tokens = (metric.match(/[A-Z]+(?=[A-Z][a-z]|[^A-Za-z]|$)|[A-Z]?[a-z]+|[0-9]+/gu) ?? []).map((token) => token.toLowerCase());
        return !tokens.some((token) => FAULT_TOKENS.has(token)) && (tokens.some((token) => HIGHER_TOKENS.has(token)) || Array.window(tokens, 2).some(([left, right]) => HIGHER_TOKENS.has(`${left}${right}`) || (left === 'per' && (right === 'second' || right === 'sec')))) ? 'higher' : 'lower';
    };

    // --- [CODECS]

    static readonly Json = Schema.fromJsonString(Suite);

    static readonly read = (file: string) => NxWorkspace.decodeOptionalFile(Suite.Json, file);

    // --- [ROUNDS]

    static readonly merge = (rounds: Array.NonEmptyReadonlyArray<Suite>): Effect.Effect<Suite, NxError> => {
        const first = Array.headNonEmpty(rounds);
        const grouped = Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name'));
        const divergent = Record.keys(
            Record.filter(grouped, (entries) => {
                const head = Array.headNonEmpty(entries);
                const required = Record.toEntries(head.metrics);
                return (
                    entries.length !== rounds.length ||
                    entries.some(
                        ({ digest, metrics }) => digest !== head.digest || Record.keys(metrics).length !== required.length || required.some(([metric, { unit, budget, polarity }]) => !Option.exists(Record.get(metrics, metric), (held) => held.unit === unit && held.budget === budget && held.polarity === polarity)),
                    )
                );
            }),
        );
        return Array.match(divergent, {
            onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'benchmark coverage, digest, or metric metadata changed between rounds', findings }, first.suite)),
            onEmpty: () =>
                Effect.succeed(
                    new Suite({
                        ...first,
                        benchmarks: Record.values(grouped).map((entries) => {
                            const head = Array.headNonEmpty(entries);
                            return {
                                ...head,
                                metrics: Record.map(head.metrics, (series, metric) => {
                                    const pooled = Array.map(entries, ({ metrics }) => metrics[metric]?.samples ?? series.samples);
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

    align(candidate: Suite) {
        const baseMap = validEntries(this);
        const candMap = validEntries(candidate);
        const metricPairs = Record.toEntries(baseMap).flatMap(([benchmark, baseEntry]) => {
            const candEntry = candMap[benchmark];
            return candEntry === undefined ? [] : Record.toEntries(baseEntry.metrics).map(([metric, baseline]) => ({ benchmark, metric, baseline, candidate: candEntry.metrics[metric] }));
        });
        const [present, missingMetrics] = Array.partition(metricPairs, ({ benchmark, metric, baseline, candidate: candSeries }) => (candSeries === undefined ? Result.fail({ benchmark, metric }) : Result.succeed({ benchmark, metric, baseline, candidate: candSeries })));
        const paired = present.map(({ benchmark, metric, baseline, candidate: candSeries }) => {
            const baseScale = scaleOf(baseline);
            const candScale = scaleOf(candSeries);
            return {
                benchmark,
                metric,
                baseline,
                candidate: candSeries,
                ...Option.all({
                    base: baseScale.pipe(Option.orElse(() => (baseline.unit === undefined ? candScale : Option.none()))),
                    cand: candScale.pipe(Option.orElse(() => (candSeries.unit === undefined ? baseScale : Option.none()))),
                }).pipe(
                    Option.match({
                        onNone: () => ({ isTimed: false, unit: baseline.unit ?? candSeries.unit, baseSample: sampleOf(baseline), candSample: sampleOf(candSeries), baseRounds: roundsOf(baseline), candRounds: roundsOf(candSeries) }),
                        onSome: ({ base, cand }) => ({ isTimed: true, unit: 'ns', baseSample: sampleOf(baseline, base), candSample: sampleOf(candSeries, cand), baseRounds: roundsOf(baseline, base), candRounds: roundsOf(candSeries, cand) }),
                    }),
                ),
            };
        });
        return {
            missingBenchmarks: Array.difference(Record.keys(baseMap), Record.keys(candMap)),
            addedBenchmarks: Array.difference(Record.keys(candMap), Record.keys(baseMap)),
            missingMetrics,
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

const sampleOf = (series: Suite['benchmarks'][number]['metrics'][string], scale = 1) => Sample.of(scale === 1 ? series.samples : series.samples.map((value) => value * scale));

const roundsOf = (series: Suite['benchmarks'][number]['metrics'][string], scale = 1) => (series.rounds ?? [series.samples]).map((round) => (scale === 1 ? round : round.map((value) => value * scale)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suite };
