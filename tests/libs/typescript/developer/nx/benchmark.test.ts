import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { basename, join } from 'node:path';
import { execPath } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Ratchet } from '@rasm/nx/benchmark/ratchet';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Number, Option, Order, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Csv } from 'effect/encoding';
import { describe, expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = (typeof Suite.Encoded)['benchmarks'][number]['metrics'][string];

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const MICRO_POLICY = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1 });
const HOST_POLICY = new Policy({ alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 });

// --- [MODELS] --------------------------------------------------------------------------

const BudgetFile = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rounded = Number.round(12);

const compared = (baseline: readonly number[], candidate: readonly number[]) => Sample.of(baseline).compare(Sample.of(candidate));

const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks']): Suite => Schema.decodeSync(Suite)({ ecosystem: 'cpp', suite: 'unit', benchmarks });

const observed = (rounds: NonNullable<Probe['rounds']>, metadata: Omit<Probe, 'samples' | 'rounds'> = {}): Probe => ({
    ...metadata,
    samples: Array.flatten(rounds),
    rounds,
});

const timing = (rounds: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { wall_ns: observed(rounds, { unit }) } }]);

const storedCounts = (instructions: number, bytes: number, live = 0) =>
    suiteOf([
        {
            name: 'hot',
            metrics: {
                instructions: { samples: [instructions], budget: 'instructions', sampling: 'exact' },
                alloc_bytes: observed(
                    Array.makeBy(6, (index) => [bytes + index] as const),
                    { unit: 'bytes' },
                ),
                live_bytes: { samples: [live], unit: 'bytes', budget: 'zero-tolerance' },
            },
        },
    ]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Sample, () => {
    it('matches the exact signed-rank probability for mixed signs and exact tied magnitudes', () => {
        const mixed = Sample.signedRank([6, 8, 14, 16, 23, 24, 28, 29, 41, -48, 49, 56, 60, -67, 75], 0.05);
        const tied = Sample.signedRank([1, 1, 1, 1, 1, 1, -1, -1], 0.05);

        expect([mixed.pValue, tied.pValue]).toStrictEqual([0.041259765625, 74 / 256]);
    });

    it('uses exact rank permutations for small independent samples and a normal approximation for large samples', () => {
        const ramp = Array.makeBy(25, (index) => 100 + index);
        const slower = Array.makeBy(25, (index) => 150 + index);
        const disjoint = compared([1, 2, 3, 4], [5, 6, 7, 8]);
        const oneInversion = compared([1, 2, 4], [3, 5, 6]);
        const reversed = compared([5, 6, 7, 8], [1, 2, 3, 4]);
        const tied = compared([10, 10, 10, 11, 11, 12], [12, 13, 14, 15, 16, 17]);
        const large = compared(ramp, slower);
        const identical = compared(ramp, ramp);

        expect({
            disjoint: { ...Struct.pick(disjoint, ['exact', 'u', 'shift']), pValue: rounded(disjoint.pValue) },
            oneInversion: { ...Struct.pick(oneInversion, ['exact', 'u']), pValue: rounded(oneInversion.pValue) },
            reversed: { ...Struct.pick(reversed, ['exact', 'shift']), pValue: rounded(reversed.pValue) },
            tied: { exact: tied.exact, significant: tied.pValue > 0 && tied.pValue < 0.05 },
            large: { ...Struct.pick(large, ['exact', 'shift']), significant: large.pValue < 1e-6 },
            identical: Struct.pick(identical, ['exact', 'pValue']),
        }).toStrictEqual({
            disjoint: { exact: true, u: 0, shift: 1, pValue: rounded(2 / 70) },
            oneInversion: { exact: true, u: 1, pValue: rounded(4 / 20) },
            reversed: { exact: true, shift: -1, pValue: rounded(2 / 70) },
            tied: { exact: true, significant: true },
            large: { exact: false, shift: 1, significant: true },
            identical: { exact: false, pValue: 1 },
        });
    });

    it('summarizes quantiles and MAD and adjusts p-values for the false discovery rate', () => {
        expect({
            summary: Record.map(Struct.pick(Sample.of([10, 20, 30, 40, 50, 60, 70, 80, 90, 100]).summary(), ['median', 'p90', 'p95', 'iqr', 'mad']), rounded),
            adjusted: Policy.adjustPValues([0.01, 0.04, 0.03, 0.2]).map(rounded),
        }).toStrictEqual({
            summary: { median: 55, p90: 91, p95: 95.5, iqr: 45, mad: 25 },
            adjusted: [0.04, rounded(0.16 / 3), rounded(0.16 / 3), 0.2],
        });
    });

    it('keeps empty, singleton, non-finite, all-tied, and zero or negative median input finite without -0 leaks', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity, NEGATIVE_INFINITY: negativeInfinity } = globalThis.Number;
        const facts = ['pValue', 'shift', 'deltaRatio', 'exact'] as const;
        const negZeroCompare = compared([0, 0, 0], [-0, -0, -0]);

        expect({
            empty: Sample.of([]).summary(),
            filtered: Struct.pick(Sample.of([10, nan, 20, infinity, 30, negativeInfinity]).summary(), ['count', 'min', 'max', 'median']),
            singletonSame: Struct.pick(compared([5], [5]), facts),
            singletonOrdered: Struct.pick(compared([1], [2]), facts),
            allTied: Struct.pick(compared([7, 7, 7, 7, 7], [7, 7, 7, 7, 7]), facts),
            emptyBaseline: Struct.pick(compared([], [1, 2, 3]), facts),
            positiveZero: [Object.is(Sample.of([-0]).median, 0), Object.is(negZeroCompare.deltaRatio, 0)],
            fromZero: compared([0, 0, 0, 0], [5, 5, 5, 5]).deltaRatio,
            belowZero: rounded(compared([-100, -100, -100, -100], [-120, -120, -120, -120]).deltaRatio),
            adjusted: Policy.adjustPValues([0.01, nan, 0.02]).map(rounded),
            adjustedEmpty: Policy.adjustPValues([]),
        }).toStrictEqual({
            empty: { count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 },
            filtered: { count: 3, min: 10, max: 30, median: 20 },
            singletonSame: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            singletonOrdered: { pValue: 1, shift: 1, deltaRatio: 1, exact: true },
            allTied: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            emptyBaseline: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            positiveZero: [true, true],
            fromZero: 1,
            belowZero: -0.2,
            adjusted: [0.03, 1, 0.03],
            adjustedEmpty: [],
        });
    });
});

describe(Policy, () => {
    it('uses each paired process once, detecting a consistent ratio through widely different process medians', () => {
        const old = [[100], [4000], [120], [4500], [140], [5000]] as const;
        const next = [[110], [4400], [132], [4950], [154], [5500]] as const;
        const comparison = MICRO_POLICY.evaluateSuite(timing(old), timing(next), 'paired');

        expect(comparison.regressed.map(({ deltaRatio, lower, upper, pValue, qValue, n }) => ({ deltaRatio: rounded(deltaRatio), lower: rounded(lower ?? 0), upper: rounded(upper ?? 0), pValue, qValue, n }))).toStrictEqual([{ deltaRatio: 0.1, lower: 0.1, upper: 0.1, pValue: 2 / 64, qValue: 2 / 64, n: 6 }]);
    });

    it('refuses five paired rounds or three count rounds regardless of the number of samples within them', () => {
        const base = Array.replicate(Array.replicate(1000, 100), 5);
        const next = Array.replicate(Array.replicate(2000, 100), 5);
        const stored = (sample: number) => suiteOf([{ name: 'hot', metrics: { instructions: observed(Array.replicate(Array.replicate(sample, 100), 3), { budget: 'instructions' }) } }]);
        const paired = MICRO_POLICY.evaluateSuite(timing(base), timing(next), 'paired');
        const counts = MICRO_POLICY.evaluateSuite(stored(100), stored(120));
        const highAlpha = new Policy({ alpha: 0.2 }).evaluateSuite(timing(base), timing(next), 'paired');

        expect({
            paired: paired.insufficient.map(({ statistic, pValue }) => [statistic, pValue]),
            stored: counts.insufficient.map(({ metric, pValue }) => [metric, pValue]),
            highAlpha: highAlpha.insufficient.map(({ statistic, pValue }) => [statistic, pValue]),
            pairs: [1, 12, 25, 51].map((metrics) => Policy.pairsFor(metrics)),
            rounds: [1, 6, 23, 85].map((metrics) => Policy.roundsFor(metrics)),
        }).toStrictEqual({
            paired: [
                ['median', 0.0625],
                ['p90', 0.0625],
            ],
            stored: [['instructions', 0.1]],
            highAlpha: [['median', 0.0625]],
            pairs: [6, 9, 10, 11],
            rounds: [4, 5, 6, 7],
        });
    });

    it('corrects median and P90 over one family and independently catches persistent upper-tail changes', () => {
        const steady = Array.replicate(Array.replicate(1000, 10), 7);
        const tails = Array.replicate([...Array.replicate(1000, 8), 2100, 2250] as const, 7);
        const comparison = MICRO_POLICY.evaluateSuite(timing(steady), timing(tails), 'paired');

        expect(comparison.comparisons.map(({ statistic, pValue, qValue, status, reason }) => [statistic, pValue, qValue, status, reason])).toStrictEqual([
            ['median', 1, 1, 'unchanged', undefined],
            ['p90', 2 / 128, 4 / 128, 'regressed', 'tail-regression'],
        ]);
    });

    it('refuses changed digest, units, and pair coverage while normalizing compatible time scales', () => {
        const rounds = [[1], [1.05], [0.95], [1.1], [0.9], [1.03]] as const;
        const baseline = timing(rounds, 'ms');
        const converted = Array.map(rounds, ([value]) => [value * 1000] as const);
        const changed = suiteOf(baseline.benchmarks.map((entry) => ({ ...entry, digest: 'second-workload' })));
        const paired = (candidate: Suite) => MICRO_POLICY.evaluateSuite(baseline, candidate, 'paired');
        const assertions = {
            converted: paired(timing(converted, 'μs')).comparisons.map(({ unit, status }) => [unit, status]),
            mismatched: paired(timing(rounds, 'ops/s')).incompatible,
            changed: paired(changed).incompatible,
            missingObservation: paired(timing([[1000]], 'ns')).insufficient.map(({ reason }) => reason),
        };

        expect(assertions).toStrictEqual({
            converted: [['ns', 'unchanged']],
            mismatched: ['hot [wall_ns]: unit, polarity, budget, or sampling differs'],
            changed: ['hot [wall_ns]: workload digest differs'],
            missingObservation: ['invalid-observations'],
        });
    });

    it('evaluates sampled counts at their own tolerance and catches one retained allocation with unchanged medians', () => {
        const first = storedCounts(1000, 1000);
        const ceiling = HOST_POLICY.evaluateSuite(first, storedCounts(1000, 1200));
        const exact = HOST_POLICY.evaluateSuite(first, storedCounts(1100, 1010, 1));
        const uncovered = HOST_POLICY.evaluateSuite(first, suiteOf([{ name: 'cold', metrics: first.benchmarks[0]?.metrics ?? {} }]));

        expect({
            ceiling: ceiling.regressed.map(Struct.get('metric')),
            exact: exact.regressed.map(({ metric, pValue, reason }) => [metric, pValue, reason]),
            missing: uncovered.missing,
        }).toStrictEqual({
            ceiling: ['alloc_bytes'],
            exact: [
                ['instructions', undefined, 'median-regression'],
                ['live_bytes', undefined, 'zero-tolerance'],
            ],
            missing: ['hot'],
        });
    });
});

describe(Suite, () => {
    it('retains each independent process reported by grouped readers when merging observations', async () => {
        const count = (values: Array.NonEmptyReadonlyArray<number>) => suiteOf([{ name: 'command', metrics: { instructions: observed(Array.map(values, (value) => [value] as const)) } }]);
        const first = count([781, 789, 793, 797]);
        const next = count([780, 784, 797, 800]);
        const combined = await Runtime(Suite.merge([first, next]));

        expect({
            rounds: combined.benchmarks[0]?.metrics['instructions']?.rounds,
            acquisition: MICRO_POLICY.required(first, 'stored'),
        }).toStrictEqual({ rounds: [[781], [789], [793], [797], [780], [784], [797], [800]], acquisition: 1 });
    });

    it('infers polarity from camelCase, acronym, and snake_case metric names', () => {
        const higher = ['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_sec', 'IPC'];
        const lower = ['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'];

        expect(Array.groupBy([...higher, ...lower], Suite.inferPolarity)).toStrictEqual({ higher, lower });
    });

    it('resolves caller-scoped baseline paths and round-trips atomic writes with no staging residue', async ({ workspace }) => {
        const directory = join(workspace.root, 'baselines');
        const host = { directory, platform: 'darwin', arch: 'arm64' };
        const resolved = Suite.resolvePath({ ...host, ecosystem: 'cpp', suite: 'boundary' });
        const payload = suiteOf([{ name: 'eval', metrics: { cpu_time: { samples: [120, 122, 118, 121], unit: 'ns' } } }]);
        await Runtime(payload.writeAtomic(resolved));

        expect({
            resolved,
            gpuResolved: Suite.resolvePath({ ...host, ecosystem: 'blender', suite: 'darkroom', gpu: 'metal' }),
            loaded: await Runtime(Suite.read(resolved)),
            missing: await Runtime(Suite.read(join(workspace.root, 'nonexistent.json'))),
            files: readdirSync(join(directory, 'cpp/darwin-arm64')),
        }).toStrictEqual({
            resolved: join(directory, 'cpp/darwin-arm64/boundary.json'),
            gpuResolved: join(directory, 'blender/darwin-arm64-metal/darkroom.json'),
            loaded: Option.some(payload),
            missing: Option.none(),
            files: ['boundary.json'],
        });
    });
});

describe(Ratchet, () => {
    it('accepts tightened directory files on detached HEAD, ignores nested subdirectories, atomically rolls back loosened files and orphans, and allows overrides under force', async ({ workspace }) => {
        const directory = 'budgets';
        const name = 'café-bench.budget.json';
        const guarded = (files: Record.ReadonlyRecord<string, string>, force = false) =>
            Runtime(
                new Ratchet({ root: workspace.root, force }).guardDirectory({
                    directory: join(workspace.root, directory),
                    suffix: '.budget.json',
                    decode: (text, origin) => Schema.decodeEffect(BudgetFile)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [origin] }, origin))),
                    validate: ({ committed, prior, updated }) =>
                        Record.toEntries({ ...prior, ...committed }).flatMap(([file, baseline]) =>
                            UndefinedOr.match(updated[file], {
                                onUndefined: () => [`${file}: removed`],
                                onDefined: (candidate) =>
                                    Record.toEntries(baseline).flatMap(([metric, limit]) =>
                                        UndefinedOr.match(candidate[metric], {
                                            onUndefined: () => [`${file} (${metric}): removed`],
                                            onDefined: (next) => ((Suite.inferPolarity(metric) === 'higher' ? next < limit : next > limit) ? [`${file} (${metric}): loosened`] : []),
                                        }),
                                    ),
                            }),
                        ),
                    update: Effect.sync(() => workspace.write(Record.mapKeys(files, (file) => `${directory}/${file}`))),
                }),
            );
        const held = () =>
            Record.fromIterableWith(
                readdirSync(join(workspace.root, directory)).filter((entry) => entry.endsWith('.budget.json')),
                (file) => [file, readFileSync(join(workspace.root, directory, file), 'utf-8')],
            );
        const initial = Formatter.formatJson({ wallClock: 100, peakGBps: 200 });
        const tightened = Formatter.formatJson({ wallClock: 90, peakGBps: 220 });
        const loosened = Formatter.formatJson({ wallClock: 150, peakGBps: 150 });
        const git = workspace.write({ [`${directory}/${name}`]: initial, [`${directory}/nested/ignored.budget.json`]: initial }).committed();
        git('checkout', '--quiet', '--detach', 'HEAD');
        await guarded({ [name]: tightened });

        await expect(guarded({ [name]: loosened, 'orphan.budget.json': '{}' })).rejects.toThrow(/floor-guard rejected loosened/u);

        const rolledBack = held();
        await guarded({ [name]: loosened }, true);

        expect({ rolledBack, forced: held() }).toStrictEqual({ rolledBack: { [name]: tightened }, forced: { [name]: loosened } });
    });

    it('keeps prior count samples within tolerance and rejects a loosened baseline without replacing it', async ({ workspace }) => {
        const baseline = 'baselines/cpp/mixed.json';
        const path = join(workspace.root, baseline);
        const ratchet = new Ratchet({ root: workspace.root, policy: HOST_POLICY });
        workspace.write({ [baseline]: storedCounts(1000, 1000).encode() }).committed();

        const updated = await Runtime(ratchet.updateSuite(path, storedCounts(800, 1010)));

        await expect(Runtime(ratchet.updateSuite(path, storedCounts(1300, 1200)))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(Suite.read(path))).resolves.toStrictEqual(Option.some(storedCounts(800, 1000)));
        expect(updated.retained).toStrictEqual(['hot [alloc_bytes]', 'hot [live_bytes]']);
    });
});

describe('benchmark gate', () => {
    it('requires an explicit update, stores only counts, and logs each comparison before refusing a regression', async ({ workspace }) => {
        const measured = (instructions: number, duration: number) => suiteOf([...storedCounts(instructions, 1000).benchmarks, { name: 'timer', metrics: { wall_ns: { samples: [duration], unit: 'ns' } } }]);
        const check = (candidate: Suite, updateBaseline = false) =>
            Runtime(
                BenchGate.open({
                    root: workspace.root,
                    ecosystem: 'cpp',
                    suite: 'unit',
                    baselinesDir: 'baselines',
                    ledgerPath: 'ledger/decision.tsv',
                    artifact: join(workspace.root, 'suite.json'),
                    updateBaseline,
                }).pipe(Effect.flatMap((gate) => gate.check(candidate))),
            );
        const path = Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'cpp', suite: 'unit', cpuCores: availableParallelism() });

        await expect(check(measured(1000, 750))).rejects.toThrow(/run -c update/u);

        await check(measured(1000, 750), true);
        await check(measured(800, 100_000));

        await expect(check(measured(1300, 100))).rejects.toThrow(/regressed:median-regression/u);

        const ledger = readFileSync(join(workspace.root, 'ledger/decision.tsv'), 'utf-8');
        const decisions = await Runtime(Stream.make(ledger).pipe(Stream.pipeThroughChannel(Csv.decodeString({ delimiter: '\t', headers: true })), Stream.runCollect));
        const artifact = await Runtime(Suite.read(join(workspace.root, 'suite.json')));

        expect(decisions.map(({ mode, metric, decision }) => [mode, metric, decision])).toStrictEqual([
            ['stored', 'instructions', 'keep'],
            ['stored', 'alloc_bytes', 'unchanged'],
            ['stored', 'live_bytes', 'unchanged'],
            ['stored', 'instructions', 'revert'],
            ['stored', 'alloc_bytes', 'unchanged'],
            ['stored', 'live_bytes', 'unchanged'],
        ]);
        await expect(Runtime(Suite.read(path)).then(Option.map(Struct.get('benchmarks')))).resolves.toStrictEqual(Option.some(storedCounts(1000, 1000).benchmarks));
        expect(Option.map(artifact, Struct.get('benchmarks'))).toStrictEqual(Option.some(measured(1300, 100).benchmarks));
    });

    it('separates prepared merge-base checkouts and leaves no partial checkout after a failed install', async ({ workspace }) => {
        workspace.write({ 'package.txt': 'committed input' }).committed();
        const options = { root: workspace.root, ref: 'HEAD' };
        const plain = await Runtime(BenchGate.base(options));
        const install = [execPath, '-e', 'require("node:fs").writeFileSync("prepared", "ready")'] as const;

        await expect(Runtime(BenchGate.base({ ...options, install: [execPath, '-e', 'process.exit(1)'] }))).rejects.toThrow(/exited 1/u);

        const prepared = await Runtime(BenchGate.base({ ...options, install }));

        expect({ sha: prepared.sha, archive: readFileSync(join(prepared.tree, 'package.txt'), 'utf-8'), prepared: readFileSync(join(prepared.tree, 'prepared'), 'utf-8'), plain: existsSync(join(plain.tree, 'prepared')) }).toStrictEqual({
            sha: plain.sha,
            archive: 'committed input',
            prepared: 'ready',
            plain: false,
        });
        expect(readdirSync(join(plain.tree, '..')).toSorted(Order.String)).toStrictEqual([plain.tree, prepared.tree].map((tree) => basename(tree)).toSorted(Order.String));
    });

    it.for([
        { run: 'a partial run', options: { words: ['--filter=hot'] }, pattern: /not a partial one/u },
        { run: 'an update from a diagnostic run', options: { diagnostic: true, updateBaseline: true }, pattern: /diagnostic benchmark run/u },
        { run: 'an update with no baseline folder', options: { baselinesDir: undefined, updateBaseline: true }, pattern: /baselinesDir for baseline updates/u },
    ])('refuses $run before measuring', async ({ options, pattern }, { workspace }) => {
        await expect(Runtime(BenchGate.open({ root: workspace.root, ecosystem: 'cpp', suite: 'unit', baselinesDir: 'baselines', alpha: 0.05, ...options }))).rejects.toThrow(pattern);
    });

    it.for([
        { run: 'an errored benchmark', benchmarks: [{ name: 'bad', metrics: {}, error: 'boom' }], pattern: /bad: boom/u },
        { run: 'a skipped benchmark', benchmarks: [{ name: 'idle', metrics: {}, skipped: true }], pattern: /idle: benchmark was skipped/u },
        { run: 'no benchmark', benchmarks: [], pattern: /benchmark entries/u },
    ])('refuses a run with $run and records no baseline, a forced reset included', async ({ benchmarks, pattern }, { workspace }) => {
        const opened = BenchGate.open({ root: workspace.root, ecosystem: 'cpp', suite: 'unit', baselinesDir: 'baselines', updateBaseline: true, forceBaselineReset: true, alpha: 0.05 }).pipe(Effect.flatMap(({ check }) => check(suiteOf(benchmarks))));

        await expect(Runtime(opened)).rejects.toThrow(pattern);

        expect(existsSync(join(workspace.root, 'baselines'))).toBe(false);
    });
});
