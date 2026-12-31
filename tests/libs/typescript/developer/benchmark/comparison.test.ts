import { basename, join } from 'node:path';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer } from '@effect/vitest';
import { Comparison } from '@rasm/benchmark/comparison';
import { Suite } from '@rasm/benchmark/suite';
import { Thresholds } from '@rasm/benchmark/thresholds';
import { Array, Effect, FileSystem, Number, Option, Record, Ref, Schema, Struct, UndefinedOr } from 'effect';
import { TestConsole } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeEffect(Comparison.Json);
const decodeSuite = Schema.decodeSync(Suite);
const rounded = Number.round(12);

// --- [FIXTURES] ------------------------------------------------------------------------

const exactCount = { samples: [1000], budget: 'instructions', sampling: 'exact' } as const;
const hostThresholds = new Thresholds({ minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 });
const microThresholds = new Thresholds({ noiseFloorNs: 50, allocTolerance: 0 });

const measured = (duration: number): (typeof Suite.Measurement)['Encoded'] => ({ benchmarks: [{ name: 'hot', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }] });
const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks'], host: Partial<Suite['host']> = {}): Suite => decodeSuite({ ecosystem: 'cpp', suite: 'unit', host: { platform: 'linux', arch: 'x64', ...host }, benchmarks });
const timing = (rounds: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { wall_ns: { rounds, unit } } }]);

const session = Effect.fnUntraced(function* (previous?: string) {
    const fs = yield* FileSystem.FileSystem;
    const report = join(yield* fs.makeTempDirectoryScoped(), 'reports', 'suite.json');
    yield* previous === undefined ? Effect.void : Effect.andThen(fs.makeDirectory(join(report, '..')), fs.writeFileString(report, previous));
    const order = yield* Ref.make<readonly string[]>([]);
    return {
        report,
        order: Ref.get(order),
        compare: (sides: Readonly<Record<'base' | 'head', number>>, answer: (duration: number, round: string) => (typeof Suite.Measurement)['Encoded'], thresholds: typeof Thresholds.Encoded = {}) => {
            const measure =
                (duration: number) =>
                ({ folder }: { readonly folder: string }) =>
                    Effect.as(Ref.update(order, Array.append(basename(folder))), answer(duration, basename(folder)));
            return Comparison.measure({ ecosystem: 'cpp', suite: 'unit', base: { commit: 'abc1234', measure: measure(sides.base) }, head: measure(sides.head), report, thresholds });
        },
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServices)('measured comparison', (test) => {
    test.effect(
        'alternates the build a pair runs first, keeps each round on its side, and prints the row it judged',
        Effect.fnUntraced(function* () {
            const { compare, order } = yield* session();
            const { base, head } = yield* compare({ base: 1000, head: 1020 }, (duration, round) => measured(duration + globalThis.Number(round.split('-')[1])));

            assert.deepStrictEqual(yield* order, ['base-0', 'head-0', 'head-1', 'base-1', 'base-2', 'head-2', 'head-3', 'base-3', 'base-4', 'head-4', 'head-5', 'base-5']);
            assert.deepStrictEqual([base?.host.commit, ...[base, head].map((side) => side?.benchmarks[0]?.metrics['wall_ns']?.rounds)], ['abc1234', [[1000], [1001], [1002], [1003], [1004], [1005]], [[1020], [1021], [1022], [1023], [1024], [1025]]]);
            assert.match(globalThis.String((yield* TestConsole.logLines).at(-1)), /^hot \[wall_ns, median\]: 1002\.50 -> 1022\.50 ns \(2\.00%, 1\.99% to 2\.00%\), p=3\.13e-2, q=3\.13e-2 \[unchanged\]$/v);
        }),
    );

    test.effect.each([
        { rounds: ['head-0'], sides: ['head'], last: 'head-0' },
        { rounds: ['base-1', 'head-3'], sides: ['base'], last: 'base-1' },
        { rounds: ['base-2', 'head-2'], sides: ['base', 'head'], last: 'head-2' },
    ] as const)(
        'ends the run after the first pair holding a failure of $rounds, names its build, and keeps the report before it',
        Effect.fnUntraced(function* ({ rounds, sides, last }) {
            const { compare, report, order } = yield* session('previous report\n');
            const failure = yield* Effect.flip(compare({ base: 1000, head: 1000 }, (duration, round) => (Array.contains(rounds, round) ? { benchmarks: [{ name: 'hot', metrics: {}, error: 'device lost' }] } : measured(duration))));

            assert.deepInclude(failure, { subject: 'unit', reason: { _tag: 'Incomplete', findings: Array.map(sides, (side) => `${side} hot: device lost`) } });
            assert.strictEqual((yield* order).at(-1), last);
            assert.strictEqual(yield* FileSystem.FileSystem.use((fs) => fs.readFileString(report)), 'previous report\n');
        }),
    );

    test.effect(
        'compares at least the pairs its caller asks for, replaces the report with the latest comparison, and fails with a regression',
        Effect.fnUntraced(function* () {
            const { compare, report } = yield* session('previous report\n');
            const { rows } = yield* compare({ base: 1000, head: 1000 }, measured, { minPairs: 8 });
            const { reason } = yield* Effect.flip(compare({ base: 1000, head: 1200 }, measured, { minPairs: 8, noiseFloorNs: 1 }));
            const writtenReport = yield* FileSystem.FileSystem.use((fs) => Effect.flatMap(fs.readFileString(report), decodeReport));

            assert.deepStrictEqual(rows.map(Struct.get('status')), ['unchanged']);
            assert.deepStrictEqual(reason, { _tag: 'Regressed', findings: ['hot [wall_ns, median]: 1000.00 -> 1200.00 ns (20.00%, 20.00% to 20.00%), p=7.81e-3, q=7.81e-3 [regressed]'] });
            assert.deepStrictEqual(
                [writtenReport.base, writtenReport.head].map((side) => side?.benchmarks[0]?.metrics['wall_ns']?.rounds),
                [Array.replicate([1000] as const, 8), Array.replicate([1200] as const, 8)],
            );
            assert.deepStrictEqual(writtenReport.rows.map(Struct.pick(['benchmark', 'metric', 'rounds', 'status'])), [{ benchmark: 'hot', metric: 'wall_ns', rounds: 8, status: 'regressed' }]);
        }),
    );

    test.effect.each([
        { run: 'an errored case', benchmarks: [{ name: 'bad', metrics: {}, error: 'boom' }], finding: 'head bad: boom' },
        { run: 'a case with no metric', benchmarks: [{ name: 'empty', metrics: {} }], finding: 'head empty: benchmark recorded no metrics' },
        { run: 'no case', benchmarks: [], finding: 'head no benchmark entries' },
    ])(
        'refuses a single run with $run and writes no report',
        Effect.fnUntraced(function* ({ benchmarks, finding }) {
            const { report } = yield* session();
            const { reason } = yield* Effect.flip(Comparison.measure({ ecosystem: 'cpp', suite: 'unit', head: () => Effect.succeed({ benchmarks }), report }));

            assert.deepStrictEqual(reason, { _tag: 'Incomplete', findings: [finding] });
            assert.isFalse(yield* FileSystem.FileSystem.use((fs) => fs.exists(report)));
        }),
    );

    test.effect(
        'reports a run without a base as the head alone, with no verdict',
        Effect.fnUntraced(function* () {
            const { report } = yield* session();
            yield* Comparison.measure({ ecosystem: 'cpp', suite: 'unit', head: () => Effect.succeed(measured(750)), report });
            const { base, head, rows } = yield* FileSystem.FileSystem.use((fs) => Effect.flatMap(fs.readFileString(report), decodeReport));

            assert.deepStrictEqual({ base, rows, rounds: head.benchmarks[0]?.metrics['wall_ns']?.rounds }, { base: undefined, rows: [], rounds: [[750]] });
        }),
    );

    test.effect(
        'refuses a round below the residency its thresholds ask for, and accepts it once they ask for less',
        Effect.fnUntraced(function* () {
            const { compare } = yield* session();
            const slowed = (duration: number) => ({ benchmarks: [{ name: 'hot', metrics: { wall_ns: { samples: [duration] as const, unit: 'ns' }, p_core_ratio: { samples: [0.97] as const, budget: 'residency' as const } } }] });
            const { reason } = yield* Effect.flip(compare({ base: 1000, head: 1000 }, slowed));
            const { rows } = yield* compare({ base: 1000, head: 1000 }, slowed, { minResidency: 0.97 });

            assert.deepStrictEqual(reason, { _tag: 'Refused', detail: 'P-core residency below 0.98', findings: ['base-0 hot [p_core_ratio]: 0.97'] });
            assert.deepStrictEqual(rows.map(Struct.pick(['metric', 'status'])), [{ metric: 'wall_ns', status: 'unchanged' }]);
        }),
    );

    test.effect(
        'refuses a build whose toolchain changes between its rounds, naming both, and judges the same rounds under one',
        Effect.fnUntraced(function* () {
            const { compare } = yield* session();
            const updated = (from: string) => (duration: number, round: string) => ({ ...measured(duration), host: { toolchain: round === from ? 'clang 24.1' : 'clang 24.0' } });
            const { reason } = yield* Effect.flip(compare({ base: 1000, head: 1000 }, updated('head-3')));
            const { rows } = yield* compare({ base: 1000, head: 1000 }, updated('none'));

            assert.deepStrictEqual(reason, { _tag: 'Incomplete', findings: ['head host changed between rounds, toolchain clang 24.0 against clang 24.1'] });
            assert.deepStrictEqual(rows.map(Struct.get('status')), ['unchanged']);
        }),
    );

    test.effect(
        'names each case that changes its workload, coverage, unit or exact count between rounds',
        Effect.fnUntraced(function* () {
            const { compare } = yield* session();
            const exact = { samples: [42], sampling: 'exact' } as const;
            const cases = {
                workload: { digest: 'v2', metrics: { wall_ns: { samples: [780], unit: 'ns' }, ops: exact } },
                coverage: { digest: 'v1', metrics: { ops: exact } },
                unit: { digest: 'v1', metrics: { wall_ns: { samples: [780], unit: 'B' }, ops: exact } },
                count: { digest: 'v1', metrics: { wall_ns: { samples: [780], unit: 'ns' }, ops: { ...exact, samples: [43] } } },
            } as const;
            const { reason } = yield* Effect.flip(compare({ base: 780, head: 780 }, (_, round) => ({ benchmarks: Record.collect(cases, (name, changed) => ({ name, ...(round === 'head-3' ? changed : { digest: 'v1', metrics: { wall_ns: { samples: [780], unit: 'ns' }, ops: exact } }) })) })));

            assert.deepStrictEqual(reason, {
                _tag: 'Incomplete',
                findings: ['head workload: changed between rounds, workload digest differs', 'head coverage: changed between rounds, wall_ns missing from some rounds', 'head unit: changed between rounds, wall_ns unit ns against B', 'head count [ops]: exact count changed between rounds, 42, 43'],
            });
        }),
    );
});

describe('judged comparison', () => {
    it('uses each paired process once, detecting a consistent ratio through widely different process medians', () => {
        const { rows } = Comparison.between(timing([[100], [4000], [120], [4500], [140], [5000]]), timing([[110], [4400], [132], [4950], [154], [5500]]), new Thresholds({ noiseFloorNs: 0 }));

        assert.deepStrictEqual(
            rows.map(({ deltaRatio, lower, upper, pValue, qValue, rounds, status }) => ({ ...Record.map({ deltaRatio, lower, upper }, UndefinedOr.map(rounded)), pValue, qValue, rounds, status })),
            [{ deltaRatio: 0.1, lower: 0.1, upper: 0.1, pValue: 2 / 64, qValue: 2 / 64, rounds: 6, status: 'regressed' }],
        );
    });

    it.each([
        { case: 'five pairs, at the median and P90', thresholds: microThresholds, base: timing(Array.replicate(Array.replicate(1000, 100), 5)), head: timing(Array.replicate(Array.replicate(2000, 100), 5)), rows: ['median', 'p90'] },
        { case: 'five pairs under a wide significance level', thresholds: new Thresholds({ alpha: 0.2, tailRatio: 0 }), base: timing(Array.replicate([1000] as const, 5)), head: timing(Array.replicate([2000] as const, 5)), rows: ['median'] },
        { case: 'seven pairs of which three moved', thresholds: microThresholds, base: timing(Array.replicate([1000] as const, 7)), head: timing([[1000], [1000], [1000], [1000], [1500], [1500], [1500]]), rows: ['median'] },
        {
            case: 'three processes of a sampled count',
            thresholds: microThresholds,
            base: suiteOf([{ name: 'hot', metrics: { instructions: { rounds: Array.replicate([100] as const, 3), budget: 'instructions' } } }]),
            head: suiteOf([{ name: 'hot', metrics: { instructions: { rounds: Array.replicate([120] as const, 3), budget: 'instructions' } } }]),
            rows: ['median'],
        },
    ])('needs more than $case', ({ thresholds, base, head, rows }) => {
        assert.deepStrictEqual(
            Comparison.between(base, head, thresholds).rows.map(({ statistic, status }) => `${statistic} ${status}`),
            rows.map((statistic) => `${statistic} insufficient`),
        );
    });

    it('needs a seventh pair once two cases share the significance level', () => {
        const pair = (duration: number, rounds: number) => suiteOf(['a', 'b'].map((name) => ({ name, metrics: { wall_ns: { rounds: Array.replicate([duration] as const, rounds), unit: 'ns' } } })));

        assert.deepStrictEqual(
            [6, 7].map((rounds) => Comparison.between(pair(1000, rounds), pair(2000, rounds)).rows.map(Struct.get('status'))),
            [
                ['insufficient', 'insufficient'],
                ['regressed', 'regressed'],
            ],
        );
    });

    it('catches an upper tail behind a level median, and corrects both tests as one family', () => {
        const steady = Array.replicate(Array.replicate(1000, 100), 7);
        const tails = Array.replicate(Array.appendAll(Array.replicate(1000, 80), Array.replicate(2100, 20)), 7);

        assert.deepStrictEqual(Comparison.between(timing(steady), timing(tails), microThresholds).rows.map(Struct.pick(['statistic', 'pValue', 'qValue', 'status'])), [
            { statistic: 'median', pValue: 1, qValue: 1, status: 'unchanged' },
            { statistic: 'p90', pValue: 2 / 128, qValue: 4 / 128, status: 'regressed' },
        ]);
    });

    it('ignores a shift under the noise floor, and reads the direction of a metric from its name', () => {
        const suiteWith = (metric: string, value: number) => suiteOf([{ name: 'hot', metrics: { [metric]: { rounds: Array.replicate([value] as const, 6) } } }]);
        const timed = (value: number) => timing(Array.replicate([value] as const, 6));
        const statuses = (metric: string, from: number, to: number) => Comparison.between(suiteWith(metric, from), suiteWith(metric, to), microThresholds).rows.map(Struct.get('status'));
        const slowed = (to: number) => Comparison.between(timed(100), timed(to), microThresholds).rows.map(Struct.get('status'));

        assert.deepStrictEqual({ under: slowed(140), over: slowed(160), slower: statuses('fps', 60, 30), faster: statuses('fps', 30, 60) }, { under: ['unchanged'], over: ['regressed'], slower: ['regressed'], faster: ['improved'] });
    });

    it('gives a sampled count the ratio interval of its rank test', () => {
        const counted = (rounds: Array.NonEmptyReadonlyArray<readonly [number]>) => suiteOf([{ name: 'hot', metrics: { alloc_count: { rounds } } }]);
        const [row] = Comparison.between(counted([[1], [2], [4], [8]]), counted([[16], [32], [64], [128]])).rows;

        assert.deepStrictEqual(
            UndefinedOr.map(row, ({ deltaRatio, lower, upper, pValue }) => ({ ...Record.map({ deltaRatio, lower, upper }, UndefinedOr.map(rounded)), pValue: UndefinedOr.map(pValue, rounded) })),
            { deltaRatio: 15, lower: 1, upper: 127, pValue: rounded(2 / 70) },
        );
    });

    it('leaves a shift its spread may carry past the tolerance undecided, and decides it over the rounds it asks for', () => {
        const spread = [0.97, 1.01, 1.02, 1.04, 1.06, 1.08];
        const compared = (rounds: number) => Comparison.between(timing(Array.replicate([1000] as const, rounds)), timing(Array.makeBy(rounds, (index) => [1000 * Array.getUnsafe(spread, index % spread.length)] as const)), new Thresholds({ noiseFloorNs: 0 })).rows;
        const short = Array.getUnsafe(compared(6), 0);
        const roundsNeeded = Option.fromUndefinedOr(short.roundsNeeded).pipe(Option.getOrThrow);
        const enough = Array.getUnsafe(compared(roundsNeeded), 0);

        assert.deepStrictEqual([short.status, enough.status, enough.roundsNeeded], ['undecided', 'unchanged', undefined]);
        assert.isBelow(Option.fromUndefinedOr(enough.upper).pipe(Option.getOrThrow), 0.05);
    });

    it('judges sampled counts at their own tolerance, exact ones by any change and zero-tolerance ones by their worst', () => {
        const sampled = (values: Array.NonEmptyReadonlyArray<number>, unit = 'bytes') => suiteOf([{ name: 'hot', metrics: { alloc_bytes: { rounds: Array.map(values, (value) => [value] as const), unit } } }]);
        const bytes = (start: number) => sampled(Array.makeBy(6, (index) => start + index));
        const exact = (count: number) => suiteOf([{ name: 'hot', metrics: { passes: { samples: [count], sampling: 'exact' } } }]);
        const live = (peak: number) => suiteOf([{ name: 'hot', metrics: { live_bytes: { samples: [1, peak, 2], unit: 'bytes', budget: 'zero-tolerance' } } }]);
        const judged = (base: Suite, head: Suite) => Comparison.between(base, head, hostThresholds).rows.map(({ statistic, status, deltaRatio }) => `${statistic} ${deltaRatio.toFixed(3)} ${status}`);

        assert.deepStrictEqual(
            {
                near: judged(bytes(1000), bytes(1010)),
                far: judged(bytes(1000), bytes(1200)),
                fromZero: judged(sampled(Array.replicate(0, 6)), sampled(Array.replicate(5, 6))),
                belowZero: judged(sampled(Array.replicate(-1000, 6)), sampled(Array.replicate(-1200, 6))),
                exact: judged(exact(1000), exact(1001)),
                worst: judged(live(41), live(42)),
            },
            { near: ['median 0.010 unchanged'], far: ['median 0.200 regressed'], fromZero: ['median 1.000 regressed'], belowZero: ['median -0.200 improved'], exact: ['median 0.001 regressed'], worst: ['worst 0.024 regressed'] },
        );
    });

    it('compares across time units, and refuses another workload, unit, instruction set or pair count', () => {
        const rounds = [[1], [1.05], [0.95], [1.1], [0.9], [1.03]] as const;
        const base = timing(rounds, 'ms');
        const against = (head: Suite) => Struct.pick(Comparison.between(base, head), ['incompatible', 'rows']);
        const counted = (isaFeatures: string) => suiteOf([{ name: 'hot', metrics: { instructions: exactCount } }], { isaFeatures });

        assert.deepStrictEqual(
            against(
                timing(
                    Array.map(rounds, ([value]) => [value * 1000] as const),
                    'μs',
                ),
            ).rows.map(Struct.pick(['unit', 'status'])),
            [{ unit: 'ns', status: 'unchanged' }],
        );
        assert.deepStrictEqual(against(suiteOf([{ name: 'hot', digest: 'second', metrics: { wall_ns: { rounds, unit: 'ms' } } }])).incompatible, ['hot: workload digest differs']);
        assert.deepStrictEqual(against(suiteOf([{ name: 'hot', metrics: { wall_ns: { rounds, unit: 'B' } } }])).incompatible, ['hot: wall_ns unit ns against B']);
        assert.deepStrictEqual(against(timing([[1]], 'ms')).rows.map(Struct.get('status')), ['invalid']);
        assert.deepStrictEqual(Comparison.between(counted('neon'), counted('neon sve')).incompatible, ['isaFeatures neon against neon sve']);
    });

    it.effect(
        'fails with a raised count, naming the notes of its case',
        Effect.fnUntraced(function* () {
            const counted = (count: number, notes: readonly string[] = []) => suiteOf([{ name: 'cold', notes, metrics: { alloc_count: { samples: [count], sampling: 'exact' } } }]);
            const { reason } = yield* Effect.flip(Comparison.between(counted(3), counted(4, ['1 allocations in push'])).accept);

            assert.deepStrictEqual(reason, { _tag: 'Regressed', findings: ['cold [alloc_count, median]: 3.00 -> 4.00 (33.33%) [regressed]\n    1 allocations in push'] });
        }),
    );

    it.effect(
        'accepts what the head adds, fails with what it drops, and names both with what they mean',
        Effect.fnUntraced(function* () {
            const counted = suiteOf([{ name: 'hot', metrics: { instructions: exactCount } }]);
            const extended = suiteOf([
                { name: 'hot', metrics: { instructions: exactCount, passes: { samples: [3], sampling: 'exact' } } },
                { name: 'extra', metrics: { instructions: exactCount } },
            ]);
            const extendedComparison = yield* Comparison.between(counted, extended).accept;
            const shrunk = Comparison.between(extended, counted);

            assert.deepStrictEqual(Struct.pick(extendedComparison, ['added', 'dropped']), { added: ['hot [passes]', 'extra'], dropped: [] });
            assert.deepStrictEqual(extendedComparison.unmatched, ['added, measured by the head alone, judged once the base holds them: hot [passes], extra']);
            assert.deepStrictEqual(shrunk.unmatched, ['dropped, measured by the base alone, which fails the run until the base lacks them too: hot [passes], extra']);
            assert.deepStrictEqual((yield* Effect.flip(shrunk.accept)).reason, { _tag: 'Incomplete', findings: ['dropped from the head: hot [passes]', 'dropped from the head: extra'] });
        }),
    );

    it.effect(
        'refuses two builds that measured rates alone',
        Effect.fnUntraced(function* () {
            const rates = suiteOf([{ name: 'hot', metrics: { items_per_second: { samples: [900] } } }]);

            assert.deepStrictEqual((yield* Effect.flip(Comparison.between(rates, rates).accept)).reason, { _tag: 'Incomplete', findings: ['no metric measured in both builds'] });
        }),
    );
});
