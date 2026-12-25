import { Array, Option, Record, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FAULT_TOKENS = new Set(['error', 'errors', 'exception', 'exceptions', 'alloc', 'allocs', 'allocation', 'allocations', 'fault', 'faults', 'miss', 'misses', 'drop', 'drops', 'gc', 'leak', 'leaks', 'contention']);
const HIGHER_TOKENS = new Set(['throughput', 'bandwidth', 'bw', 'gflops', 'tflops', 'gbps', 'mbps', 'kbps', 'tbps', 'bps', 'fps', 'ipc', 'ops', 'qps', 'rps']);
const TIME_UNIT_NS: Record.ReadonlyRecord<string, number> = { ns: 1, us: 1e3, µs: 1e3, μs: 1e3, ms: 1e6, s: 1e9 };

// --- [TYPES] ---------------------------------------------------------------------------

const Host = Schema.Struct({
    ...Struct.Record(['platform', 'arch'] as const, Schema.NonEmptyString),
    ...Struct.Record(['gpu', 'toolchain', 'isaFeatures', 'nodeVersion', 'v8Version'] as const, Schema.optionalKey(Schema.NonEmptyString)),
    ...Struct.Record(['cpuModel', 'commit', 'capturedAt'] as const, Schema.optionalKey(Schema.String)),
    cpuCores: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    pCoreRatio: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))),
    runtimeFlags: Schema.String.pipe(Schema.Array, Schema.optionalKey),
});
const Values = Schema.NonEmptyArray(Schema.Finite);
const Series = Schema.Struct({
    rounds: Schema.NonEmptyArray(Values),
    unit: Schema.optionalKey(Schema.NonEmptyString),
    sampling: Schema.Literals(['exact', 'sampled', 'context']),
    polarity: Schema.Literals(['lower', 'higher']),
    budget: Schema.Literals(['latency', 'zero-tolerance', 'ceiling', 'instructions', 'residency']),
});
const traits = Struct.map(Struct.omit(Series.fields, ['rounds', 'unit']), Schema.optionalKey);
const Reading = Schema.Union([Schema.Struct({ ...Struct.pick(Series.fields, ['rounds', 'unit']), ...traits }), Schema.Struct({ samples: Values, ...Struct.pick(Series.fields, ['unit']), ...traits })]);
const Entry = Schema.Struct({ name: Schema.NonEmptyString, metrics: Schema.Record(Schema.String, Series), ...Struct.Record(['digest', 'error'] as const, Schema.optionalKey(Schema.String)), notes: Schema.String.pipe(Schema.Array, Schema.optionalKey) });

class Suite extends Schema.Class<Suite, { readonly brand: unique symbol }>('Suite')({ ...Struct.Record(['ecosystem', 'suite'] as const, Schema.NonEmptyString), host: Host, benchmarks: Schema.Array(Entry) }) {
    static readonly Case = Entry.mapFields(Struct.assign({ metrics: Schema.Record(Schema.String, Reading) }));
    static readonly Measurement = Schema.Struct({
        benchmarks: Schema.Array(Suite.Case).check(Schema.makeFilter((entries) => Array.match(Record.keys(Record.filter(Array.groupBy(entries, Struct.get('name')), ({ length }) => length > 1)), { onEmpty: () => true, onNonEmpty: (repeated) => `Benchmark names repeat: ${repeated.join(', ')}` }))),
        host: Schema.optionalKey(Host.mapFields(Struct.map(Schema.optionalKey))),
    });

    static readonly inferPolarity = (metric: string): typeof Series.fields.polarity.Type => {
        const tokens = String.noCase(metric).split(' ');
        return !tokens.some((token) => FAULT_TOKENS.has(token)) && (tokens.some((token) => HIGHER_TOKENS.has(token)) || Array.window(tokens, 2).some(([left, right]) => HIGHER_TOKENS.has(`${left}${right}`) || (left === 'per' && (right === 'second' || right === 'sec')))) ? 'higher' : 'lower';
    };
    static readonly isTiming = (metric: string, { unit = '' }: { readonly unit?: string }): boolean => unit in TIME_UNIT_NS || /(?:^|_)(?:cycles|energy_nj|ns)$/v.test(metric);

    static readonly of = ({ benchmarks, host }: typeof Suite.Measurement.Type, stated: Pick<Suite, 'ecosystem' | 'suite' | 'host'>): Suite =>
        new Suite({
            ...stated,
            host: { ...stated.host, ...host },
            benchmarks: benchmarks.map((entry) => ({
                ...(Record.isEmptyReadonlyRecord(entry.metrics) && { error: 'benchmark recorded no metrics' }),
                ...entry,
                metrics: Record.map(entry.metrics, ({ unit, ...reading }, metric) => {
                    const scale = Option.fromUndefinedOr(unit).pipe(Option.flatMap((name) => Record.get(TIME_UNIT_NS, name)));
                    const rounds = 'rounds' in reading ? reading.rounds : Array.of(reading.samples);
                    return {
                        polarity: Suite.inferPolarity(metric),
                        budget: 'latency' as const,
                        sampling: 'sampled' as const,
                        ...Struct.pick(reading, ['polarity', 'budget', 'sampling']),
                        rounds: Option.match(scale, {
                            onNone: () => rounds,
                            onSome: (factor) =>
                                Array.map(
                                    rounds,
                                    Array.map((value) => value * factor),
                                ),
                        }),
                        ...(unit !== undefined && { unit: Option.match(scale, { onNone: () => unit, onSome: () => 'ns' }) }),
                    };
                }),
            })),
        });

    static readonly regime = (metric: string, series: typeof Series.Type): 'residency' | 'context' | 'timing' | 'zero-tolerance' | 'exact' | 'sampled' =>
        Array.findFirst(
            [
                ['residency', series.budget === 'residency'],
                ['context', series.sampling === 'context' || /(?:^|_)(?:(?:per_)?second|per_sec|ratio|throughput)$/v.test(metric) || /\/(?:s|sec|second)$/v.test(series.unit ?? '')],
                ['timing', Suite.isTiming(metric, series)],
                ['zero-tolerance', series.budget === 'zero-tolerance'],
                ['exact', series.sampling === 'exact'],
            ] as const,
            ([, holds]) => holds,
        ).pipe(
            Option.map(([regime]) => regime),
            Option.getOrElse(() => 'sampled' as const),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suite };
