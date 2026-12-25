import { availableParallelism, cpus } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import padjust from '@stdlib/stats-padjust';
import { Array, Console, DateTime, Effect, FileSystem, Formatter, Function, Iterable, Match, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { BenchmarkError } from '#/errors';
import { Sample } from '#/sample';
import { Suite } from '#/suite';
import { Thresholds } from '#/thresholds';

// --- [TYPES] ---------------------------------------------------------------------------

type Series = Suite['benchmarks'][number]['metrics'][string];

const Row = Schema.Struct({
    ...Struct.Record(['benchmark', 'metric'] as const, Schema.String),
    unit: Schema.optionalKey(Schema.String),
    statistic: Schema.Literals(['median', 'p90']),
    ...Struct.Record(['baseMedian', 'headMedian', 'n', 'deltaRatio'] as const, Schema.Finite),
    ...Struct.Record(['lower', 'upper', 'pValue', 'qValue'] as const, Schema.optionalKey(Schema.Finite)),
    status: Schema.Literals(['regressed', 'improved', 'unchanged', 'insufficient']),
    reason: Schema.optionalKey(Schema.Literals(['invalid-observations', 'insufficient-resolution', 'zero-tolerance', 'tail-regression', 'median-regression'])),
});

class Comparison extends Schema.Class<Comparison, { readonly brand: unique symbol }>('Comparison')({ schemaVersion: Schema.tag(2), head: Suite, base: Schema.optionalKey(Suite), rows: Schema.Array(Row), ...Struct.Record(['added', 'dropped', 'incompatible'] as const, Schema.Array(Schema.String)) }) {
    static readonly between = (base: Suite, head: Suite, thresholds: Thresholds = new Thresholds({})): Comparison => {
        const ours = judged(base);
        const theirs = judged(head);
        const reported = named(head);
        const [paired, rejected] = Array.partition(
            Record.toEntries(ours).flatMap(([benchmark, { digest, metrics }]) => Option.toArray(Record.get(reported, benchmark)).flatMap((entry) => Record.toEntries(metrics).map(([metric, series]) => ({ benchmark, metric, series, observed: entry.metrics[metric], sameWorkload: digest === entry.digest })))),
            ({ sameWorkload, observed, ...pair }) => {
                const conflict = [
                    [observed !== undefined, undefined],
                    [sameWorkload, 'workload digest differs'],
                    [observed !== undefined && sameTraits(pair.series, observed), 'unit, polarity, budget, or sampling differs'],
                    [pair.metric !== 'instructions' || base.host.isaFeatures === head.host.isaFeatures, 'ISA features differ'],
                ] as const;
                return Option.match(
                    Array.findFirst(conflict, ([holds]) => !holds),
                    { onNone: () => Result.succeed({ ...pair, observed: observed ?? pair.series }), onSome: ([, reason]) => Result.fail({ at: `${pair.benchmark} [${pair.metric}]`, reason }) },
                );
            },
        );
        const readings = paired.flatMap((pair) => read(pair, thresholds).map((reading) => ({ ...reading, pair })));
        const tested = readings.flatMap((reading) => Array.fromNullishOr(reading.test).map(({ pValue }) => [reading, pValue] as const));
        const adjusted = new Map(
            Array.zip(
                tested.map(([reading]) => reading),
                Array.match(tested, {
                    onEmpty: () => [],
                    onNonEmpty: (family) =>
                        padjust(
                            Array.map(family, ([, pValue]) => pValue),
                            'bh',
                        ),
                }),
            ),
        );
        const missing = rejected.filter(({ reason }) => reason === undefined).map(({ at }) => at);
        const extra = Record.toEntries(theirs).flatMap(([benchmark, { metrics }]) => Option.toArray(Record.get(ours, benchmark)).flatMap((entry) => Array.difference(Record.keys(metrics), Record.keys(entry.metrics)).map((metric) => `${benchmark} [${metric}]`)));
        return new Comparison({
            head,
            base,
            rows: readings.map((reading) => {
                const { pair, test, tolerance, delta, invalid, ...values } = reading;
                const qValue = adjusted.get(reading);
                const verdict = Match.value({
                    invalid,
                    unresolved: test !== undefined && !thresholds.resolves(tested.length, { resolution: test.resolution, ...(test.paired && { pairs: values.n }) }),
                    changed: (qValue === undefined || qValue < thresholds.alpha) && Math.abs(delta) > tolerance,
                    improved: pair.series.polarity === 'lower' ? delta <= 0 : delta >= 0,
                    regime: Suite.regime(pair.metric, pair.series),
                    statistic: values.statistic,
                }).pipe(
                    Match.withReturnType<Pick<typeof Row.Type, 'status' | 'reason'>>(),
                    Match.when({ invalid: true }, () => ({ status: 'insufficient', reason: 'invalid-observations' })),
                    Match.when({ unresolved: true }, () => ({ status: 'insufficient', reason: 'insufficient-resolution' })),
                    Match.when({ changed: false }, () => ({ status: 'unchanged' })),
                    Match.when({ improved: true }, () => ({ status: 'improved' })),
                    Match.when({ regime: 'zero-tolerance' }, () => ({ status: 'regressed', reason: 'zero-tolerance' })),
                    Match.when({ statistic: 'p90' }, () => ({ status: 'regressed', reason: 'tail-regression' })),
                    Match.orElse(() => ({ status: 'regressed', reason: 'median-regression' })),
                );
                return { ...Struct.pick(pair, ['benchmark', 'metric']), ...Struct.pick(pair.series, ['unit']), ...values, ...(test !== undefined && Struct.omit(test, ['resolution', 'paired'])), ...(qValue !== undefined && { qValue }), ...verdict };
            }),
            added: [...Array.difference(Record.keys(theirs), Record.keys(ours)), ...extra],
            dropped: [...Array.difference(Record.keys(ours), Record.keys(reported)), ...missing],
            incompatible: [...(sameSetup(base, head) ? [] : ['suite, ecosystem, host, or toolchain differs']), ...rejected.flatMap(({ at, reason }) => (reason === undefined ? [] : [`${at}: ${reason}`]))],
        });
    };

    static readonly measure = Effect.fnUntraced(function* <S extends object, E, R>({
        ecosystem,
        suite,
        head,
        base,
        measure,
        thresholds: stated = {},
        host = {},
        minimum = 1,
        report,
    }: {
        readonly ecosystem: string;
        readonly suite: string;
        readonly head: S;
        readonly base?: (S & { readonly sha: string }) | undefined;
        readonly measure: (side: S, round: { readonly suite: string; readonly folder: string; readonly scratch: string }) => Effect.Effect<(typeof Suite.Measurement)['Encoded'], E, R>;
        readonly thresholds?: typeof Thresholds.Encoded;
        readonly host?: Partial<Suite['host']>;
        readonly minimum?: number | undefined;
        readonly report?: string | undefined;
    }) {
        const thresholds = yield* Schema.decodeEffect(Thresholds)(stated).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Refused', detail: 'benchmark thresholds fall outside their bounds' }, suite)));
        const fs = yield* FileSystem.FileSystem;
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'benchmark-' });
        const cpuModel = cpus()[0]?.model;
        const machine = { platform, arch, cpuCores: availableParallelism(), ...(cpuModel !== undefined && { cpuModel }), ...host };
        const round = Effect.fnUntraced(function* (side: S & { readonly sha?: string }, label: string) {
            const folder = join(scratch, label);
            yield* Effect.acquireRelease(fs.makeDirectory(folder), () => Effect.ignore(fs.remove(folder, { recursive: true })));
            const measured = yield* measure(side, { suite, folder, scratch });
            const measurement = yield* Schema.decodeEffect(Suite.Measurement)(measured).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Undecodable' }, suite)));
            const taken = Suite.of(measurement, { ecosystem, suite, host: { ...machine, capturedAt: DateTime.formatIso(yield* DateTime.now), ...(side.sha !== undefined && { commit: side.sha }) } });
            const outside = taken.benchmarks.flatMap(({ name, metrics }) =>
                Record.toEntries(metrics).flatMap(([metric, series]) =>
                    Suite.regime(metric, series) === 'residency'
                        ? series.rounds
                              .flat()
                              .filter((share) => !Number.between(share, { minimum: thresholds.minResidency, maximum: 1 }))
                              .map((share) => `${name} [${metric}]: ${share}`)
                        : [],
                ),
            );
            return yield* refused(outside, (findings) => ({ _tag: 'Refused', detail: `P-core residency below ${thresholds.minResidency}`, findings }), taken, suite);
        }, Effect.scoped);
        const whole = (rounds: Array.NonEmptyReadonlyArray<Suite>) => {
            const [benchmarks, changed] = merge(rounds);
            const [first] = rounds;
            const faults = [...changed, ...benchmarks.flatMap(({ name, error }) => Array.fromNullishOr(error).map((text) => `${name}: ${text}`)), ...(benchmarks.length + changed.length === 0 ? ['no benchmark entries'] : [])];
            const placement = rounds.flatMap((each) => Array.fromNullishOr(each.host.pCoreRatio));
            return refused(faults, (findings) => ({ _tag: 'Incomplete', findings }), new Suite({ ...first, host: { ...first.host, ...(Array.isReadonlyArrayNonEmpty(placement) && { pCoreRatio: Array.min(placement, Number.Order) }) }, benchmarks }), suite);
        };
        const compared = Effect.fnUntraced(function* (prior: S & { readonly sha: string }) {
            const visit = (pair: number) => {
                const older = round(prior, `base-${pair}`);
                const newer = round(head, `head-${pair}`);
                return pair % 2 === 0 ? Effect.all([older, newer]) : Effect.map(Effect.all([newer, older]), ([right, left]) => [left, right] as const);
            };
            const first = yield* visit(0);
            const pairs = first.every((each) => each.benchmarks.every(({ error }) => error === undefined)) ? Number.max(minimum, thresholds.pairs(planned(first[1], thresholds))) : 1;
            const rest = yield* Effect.forEach(Iterable.drop(Iterable.makeBy(Function.identity, { length: pairs }), 1), visit);
            const [before, after] = Array.unzip(Array.make(first, ...rest));
            return Comparison.between(yield* whole(before), yield* whole(after), thresholds);
        });
        const comparison = yield* base === undefined
            ? round(head, 'head').pipe(
                  Effect.flatMap((each) => whole([each])),
                  Effect.map((taken) => new Comparison({ head: taken, rows: [], added: [], dropped: [], incompatible: [] })),
              )
            : compared(base);
        yield* Effect.forEach([...comparison.rows.map(format), ...comparison.unmatched], (line) => Console.log(line), { discard: true });
        yield* report === undefined ? Effect.void : write(report, comparison);
        return yield* comparison.accept;
    }, Effect.scoped);

    get unmatched(): readonly string[] {
        const listed = Record.toEntries({ 'dropped, measured by the base alone, which fails the run until the base lacks them too': this.dropped, 'added, measured by the head alone, judged once the base holds them': this.added });
        return listed.flatMap(([meaning, names]) => (names.length === 0 ? [] : [`${meaning}: ${names.join(', ')}`]));
    }

    get findings(): readonly string[] {
        const notes = Record.map(named(this.head), ({ notes: lines = [] }) => lines);
        return this.rows.flatMap((row) => (row.status === 'regressed' || row.status === 'insufficient' ? [[format(row), ...(notes[row.benchmark] ?? [])].join('\n    ')] : []));
    }

    get accept(): Effect.Effect<Comparison, BenchmarkError> {
        const incomplete = [...this.dropped.map((name) => `dropped from the head: ${name}`), ...this.incompatible, ...(this.base !== undefined && this.rows.length === 0 ? ['no metric measured in both builds'] : [])];
        const undecided = incomplete.length > 0 || this.rows.some(({ status }) => status === 'insufficient');
        return refused([...incomplete, ...this.findings], (findings) => ({ _tag: undecided ? 'Incomplete' : 'Regressed', findings }), this, this.head.suite);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const refused = <A>(found: readonly string[], reason: (findings: Array.NonEmptyReadonlyArray<string>) => BenchmarkError['reason'], value: A, subject: string): Effect.Effect<A, BenchmarkError> =>
    Array.match(found, { onEmpty: () => Effect.succeed(value), onNonEmpty: (findings) => Effect.fail(BenchmarkError.of(reason(findings), subject)) });

const named = ({ benchmarks }: Suite) => Record.fromIterableBy(benchmarks, Struct.get('name'));
const judged = (suite: Suite) =>
    Record.filter(
        Record.map(named(suite), (entry) => ({ ...entry, metrics: Record.filter(entry.metrics, (series, metric) => !['context', 'residency'].includes(Suite.regime(metric, series))) })),
        ({ metrics }) => !Record.isEmptyReadonlyRecord(metrics),
    );
const sameTraits = (left: Series, right: Series): boolean => (['unit', 'polarity', 'budget', 'sampling'] as const).every((trait) => left[trait] === right[trait]);
const sameSetup = (left: Suite, right: Suite): boolean => left.suite === right.suite && left.ecosystem === right.ecosystem && (['platform', 'arch', 'gpu', 'cpuCores', 'toolchain'] as const).every((fact) => left.host[fact] === right.host[fact]);

const planned = (suite: Suite, thresholds: Thresholds) => {
    const series = Record.values(judged(suite)).flatMap(({ metrics }) => Record.toEntries(metrics).map(([metric, each]) => ({ regime: Suite.regime(metric, each), rounds: each.rounds })));
    const timed = series.filter(({ regime }) => regime === 'timing');
    const sampled = series.filter(({ regime }) => regime === 'sampled').map(({ rounds }) => rounds.length);
    return { timing: timed.length + timed.filter(({ rounds }) => thresholds.hasTail(rounds)).length, sampled: sampled.length, observations: Number.ReducerMin.combineAll(sampled) };
};

const merge = (rounds: Array.NonEmptyReadonlyArray<Suite>) =>
    Array.partition(Record.values(Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name'))), (entries) => {
        const [first] = entries;
        const whole = Option.gen(function* () {
            yield* Option.liftPredicate(entries, (held) => held.length === rounds.length && held.every(({ digest, metrics }) => digest === first.digest && Record.size(metrics) === Record.size(first.metrics)));
            const metrics = yield* Option.all(
                Record.map(first.metrics, (series, metric) => {
                    const column = entries.flatMap((entry) => Array.fromNullishOr(entry.metrics[metric]));
                    const values = Array.flatMap(Array.make(series, ...column.slice(1)), Struct.get('rounds'));
                    const steady = column.length === entries.length && column.every((each) => sameTraits(series, each)) && (series.sampling !== 'exact' || new Set(values.flat()).size === 1);
                    return steady ? Option.some({ ...series, rounds: values }) : Option.none();
                }),
            );
            return { ...first, metrics };
        });
        return Array.findFirst(entries, ({ error }) => error !== undefined).pipe(
            Option.orElse(() => whole),
            Result.fromOption(() => `${first.name}: coverage, digest, or metric traits changed between rounds`),
        );
    });

const read = ({ metric, series, observed }: { readonly metric: string; readonly series: Series; readonly observed: Series }, thresholds: Thresholds) => {
    const regime = Suite.regime(metric, series);
    const both = <A>(of: (rounds: Series['rounds']) => A) => [of(series.rounds), of(observed.rounds)] as const;
    const against = ({ baseMedian, headMedian }: { readonly baseMedian: number; readonly headMedian: number }) => (baseMedian === 0 ? Math.sign(headMedian) : (headMedian - baseMedian) / Math.abs(baseMedian));
    const timed = (statistic: 'median' | 'p90', ratio: number) => {
        const [before, after] = both(Array.map((round) => Sample.of(round)[statistic]));
        const invalid = before.length !== after.length || Array.zip(before, after).some(([base, head]) => base < 0 || head < 0 || ((base === 0 || head === 0) && base !== head));
        const { shift, lower, upper, pValue, resolution } = Sample.of(invalid ? [] : Array.zipWith(before, after, (base, head) => (base === head ? 0 : Math.log(head / base)))).signedRank(thresholds.alpha);
        const baseMedian = Sample.of(before).median;
        const headMedian = Sample.of(after).median;
        const deltaRatio = Math.expm1(shift);
        return {
            statistic,
            baseMedian,
            headMedian,
            n: Math.min(before.length, after.length),
            deltaRatio,
            delta: baseMedian * deltaRatio,
            tolerance: Number.max(baseMedian * ratio, series.unit === 'ns' ? thresholds.noiseFloorNs : 0),
            invalid,
            test: { lower: Math.expm1(lower), upper: Math.expm1(upper), pValue, resolution, paired: true },
        };
    };
    const counted = (values: { readonly baseMedian: number; readonly headMedian: number }, tolerance: number) => ({
        statistic: 'median' as const,
        ...values,
        n: 1,
        deltaRatio: against(values),
        delta: values.headMedian - values.baseMedian,
        tolerance: values.baseMedian === 0 ? 0 : tolerance,
        invalid: false,
        test: undefined,
    });
    const instructions = (baseMedian: number) => Math.abs(baseMedian) * (thresholds.instructionMinDeltaRatio ?? thresholds.minDeltaRatio);
    return Match.value(regime).pipe(
        Match.when('timing', () => [timed('median', thresholds.minDeltaRatio), ...(both((rounds) => thresholds.hasTail(rounds)).every(Boolean) ? [timed('p90', thresholds.tailRatio)] : [])]),
        Match.when('sampled', () => {
            const [base, head] = both((rounds) => Sample.of(rounds.map((round) => Sample.of(round).median)));
            const values = { baseMedian: base.median, headMedian: head.median };
            const { pValue, resolution } = base.rankSum(head);
            const shifted = base.ratioTo(head, thresholds.alpha);
            const deltaRatio = Option.match(shifted, { onNone: () => against(values), onSome: ({ ratio }) => ratio - 1 });
            const tolerance = series.budget === 'instructions' ? instructions(base.median) : Math.abs(base.median) * thresholds.allocTolerance + (series.unit === 'bytes' ? thresholds.allocToleranceBytes : 0);
            return [
                {
                    ...counted(values, tolerance),
                    n: Math.min(base.sorted.length, head.sorted.length),
                    deltaRatio,
                    delta: base.median === 0 ? head.median : Math.abs(base.median) * deltaRatio,
                    test: {
                        ...shifted.pipe(
                            Option.map(({ lower, upper }) => ({ lower: lower - 1, upper: upper - 1 })),
                            Option.getOrUndefined,
                        ),
                        pValue,
                        resolution,
                        paired: false,
                    },
                },
            ];
        }),
        Match.when('zero-tolerance', () => {
            const [baseMedian, headMedian] = both((rounds) => Sample.of(rounds.flat()).quantile(series.polarity === 'lower' ? 1 : 0));
            return [counted({ baseMedian, headMedian }, 0)];
        }),
        Match.orElse(() => {
            const [baseMedian, headMedian] = both((rounds) => Sample.of(rounds.flat()).median);
            return [counted({ baseMedian, headMedian }, series.budget === 'instructions' ? instructions(baseMedian) : 0)];
        }),
    );
};

const format = ({ benchmark, metric, statistic, baseMedian, headMedian, unit, deltaRatio, pValue, qValue, status, reason }: typeof Row.Type): string =>
    `${benchmark} [${metric}, ${statistic}]: ${baseMedian.toFixed(2)} -> ${headMedian.toFixed(2)}${unit === undefined ? '' : ` ${unit}`} (${(deltaRatio * 100).toFixed(2)}%)${pValue === undefined ? '' : `, p=${pValue.toExponential(2)}, q=${qValue?.toExponential(2)}`} [${reason === undefined ? status : `${status}:${reason}`}]`;

const encodeReport = Schema.encodeSync(Comparison);
const write = Effect.fnUntraced(function* (report: string, comparison: Comparison) {
    const fs = yield* FileSystem.FileSystem;
    const folder = dirname(report);
    const name = basename(report);
    yield* fs.makeDirectory(folder, { recursive: true });
    const staged = join(yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${name}-` }), name);
    yield* fs.writeFileString(staged, `${Formatter.formatJson(encodeReport(comparison), { space: 4 })}\n`);
    yield* fs.rename(staged, report);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Comparison };
