import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Ledger } from '@rasm/nx/benchmark/ledger';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Ratchet } from '@rasm/nx/benchmark/ratchet';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Number, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { describe, expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = (typeof Suite.Encoded)['benchmarks'][number]['metrics'][string];

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const MICRO_POLICY = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1 });
const HOST_POLICY = new Policy({ alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 });
const STRICT_POLICY = new Policy({ alpha: 0.05 });

// --- [MODELS] --------------------------------------------------------------------------

class TrialRow extends Schema.Class<TrialRow, { readonly brand: unique symbol }>('TrialRow')({
    timestamp: Schema.NonEmptyString,
    commit: Schema.NonEmptyString,
    benchmark: Schema.NonEmptyString,
    baseline: Schema.Finite,
    candidate: Schema.Finite,
    decision: Schema.Literals(['keep', 'revert']),
    notes: Schema.String,
}) {}

const BudgetFile = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rounded = Number.round(12);

const compared = (baseline: readonly number[], candidate: readonly number[]) => Sample.of(baseline).compare(Sample.of(candidate));

const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks']): Suite => Schema.decodeSync(Suite)({ ecosystem: 'cpp', suite: 'unit', benchmarks });

const gated = (policy: Policy, baseline: Probe, candidate: Probe) => policy.evaluateSuite(suiteOf([{ name: 'hot', metrics: { probe: baseline } }]), suiteOf([{ name: 'hot', metrics: { probe: candidate } }]));

const shifted = (probe: Probe, shift: number) => gated(MICRO_POLICY, probe, { ...probe, samples: Array.map(probe.samples, (sample) => sample + shift) });

const allocated = (bytes: number): Probe => ({ samples: Array.replicate(bytes, 4), unit: 'bytes', budget: 'ceiling' });

const verdict = ({ passed, comparisons }: ReturnType<Policy['evaluateSuite']>) => ({ passed, verdicts: comparisons.map(({ status, reason }) => `${status}:${reason}`) });

const hotSuite = (duration: number, allocations: number, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { cpu_time: { samples: Array.replicate(duration, 5), unit }, allocs_per_iter: { samples: [...Array.replicate(0, 19), allocations], budget: 'zero-tolerance' } } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Sample, () => {
    it('computes exact Mann-Whitney p-values for small tie-free samples and a normal approximation for ties or large products', () => {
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
            tied: { exact: false, significant: true },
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
    it('holds shifts under caller noise floor or minimum ratio and rejects timing, throughput, and instruction regressions', () => {
        const steady = { samples: [10_000, 10_010, 9990, 10_000, 10_020, 9980, 10_000, 10_010], unit: 'ns' } as const;
        const instructionPolicy = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01 });

        expect({
            underNoiseFloor: verdict(shifted({ samples: [100, 101, 99, 100, 101, 99, 100, 101], unit: 'ns' }, 20)),
            underMinimumRatio: verdict(shifted(steady, 200)),
            slower: verdict(shifted(steady, 1000)),
            throughputDrop: verdict(shifted({ samples: [1000, 1010, 990, 1005, 995, 1000, 1008, 992], unit: 'ops/s', polarity: 'higher' }, -200)),
            instructionRegression: verdict(gated(instructionPolicy, { samples: [1000, 1001, 999, 1000, 1001, 999], budget: 'instructions' }, { samples: [1020, 1021, 1019, 1020, 1021, 1019], budget: 'instructions' })),
        }).toStrictEqual({
            underNoiseFloor: { passed: true, verdicts: ['unchanged:none'] },
            underMinimumRatio: { passed: true, verdicts: ['unchanged:none'] },
            slower: { passed: false, verdicts: ['regressed:median-regression'] },
            throughputDrop: { passed: false, verdicts: ['regressed:median-regression'] },
            instructionRegression: { passed: false, verdicts: ['regressed:median-regression'] },
        });
    });

    it('rejects a tail or stochastic-dominance regression behind an unchanged median, under negative baselines too', () => {
        const steady: Probe = { samples: Array.replicate(1000, 10), unit: 'ns' };
        const bimodal: Probe = { samples: [1000, 1000, 1000, 1000, 1000, 1000, 2600, 2700, 2800, 2900], unit: 'ns' };
        const negative: Probe = { samples: Array.replicate(-100, 10) };
        const tailed = gated(MICRO_POLICY, steady, bimodal);

        expect({
            medians: tailed.comparisons.map(Struct.pick(['deltaRatio', 'shift'])),
            tailed: verdict(tailed),
            strict: verdict(gated(STRICT_POLICY, steady, bimodal)),
            negativeTailed: verdict(gated(MICRO_POLICY, negative, { samples: [-100, -100, -100, -100, -100, -100, -80, -80, -80, -80] })),
            negativeWithinTail: verdict(gated(MICRO_POLICY, negative, { samples: [-100, -100, -100, -100, -100, -100, -95, -95, -95, -95] })),
        }).toStrictEqual({
            medians: [{ deltaRatio: 0, shift: 1 }],
            tailed: { passed: false, verdicts: ['regressed:tail-regression'] },
            strict: { passed: false, verdicts: ['regressed:stochastic-dominance'] },
            negativeTailed: { passed: false, verdicts: ['regressed:tail-regression'] },
            negativeWithinTail: { passed: true, verdicts: ['unchanged:none'] },
        });
    });

    it('detects an isolated p90 tail regression independent of mann-whitney bulk significance while rejecting single-outlier noise', () => {
        const baseline: Probe = { samples: Array.makeBy(30, (index) => 990 + index), unit: 'ns' };
        const tailOnly: Probe = { samples: [...Array.makeBy(24, (index) => 986 + index), 1450, 1500, 1550, 1600, 1650, 1700], unit: 'ns' };
        const isolated = gated(MICRO_POLICY, baseline, tailOnly);
        const singleGlitch = gated(MICRO_POLICY, { samples: Array.replicate(1000, 10), unit: 'ns' }, { samples: [...Array.replicate(1000, 9), 2500], unit: 'ns' });
        const noisy = gated(MICRO_POLICY, { samples: [800, 850, 900, 950, 1000, 1000, 1050, 1100, 1150, 1200, 1300, 1400], unit: 'ns' }, { samples: [810, 840, 910, 940, 990, 1010, 1040, 1110, 1160, 1210, 1350, 1580], unit: 'ns' });

        expect({
            bulkInsignificant: isolated.comparisons.every(({ pValue }) => pValue > 0.05),
            isolated: verdict(isolated),
            singleGlitch: verdict(singleGlitch),
            noisy: verdict(noisy),
        }).toStrictEqual({
            bulkInsignificant: true,
            isolated: { passed: false, verdicts: ['regressed:tail-regression'] },
            singleGlitch: { passed: true, verdicts: ['unchanged:none'] },
            noisy: { passed: true, verdicts: ['unchanged:none'] },
        });
    });

    it('rejects insignificant zero-tolerance breaches, allocation over the ceiling, and missing coverage', () => {
        const zeroed = gated(MICRO_POLICY, { samples: Array.replicate(0, 6), budget: 'zero-tolerance' }, { samples: [0, 0, 0, 0, 0, 1], budget: 'zero-tolerance' });
        const kept = { name: 'kept', metrics: { cpu_time: { samples: [100, 101, 99, 100], unit: 'ns' } } } as const;
        const covered = suiteOf([
            { name: 'kept', metrics: { ...kept.metrics, max_bytes_used: { samples: [64], unit: 'bytes' } } },
            { ...kept, name: 'dropped' },
        ]);

        expect({
            zeroed: verdict(zeroed),
            insignificant: zeroed.comparisons.every(({ pValue }) => pValue > 0.05),
            formatted: zeroed.regressed.map(Policy.formatComparison),
            overCeiling: verdict(gated(HOST_POLICY, allocated(1000), allocated(1200))),
            overZeroCeiling: verdict(gated(HOST_POLICY, allocated(0), allocated(128))),
            uncovered: Struct.pick(MICRO_POLICY.evaluateSuite(covered, suiteOf([kept])), ['passed', 'missing']),
        }).toStrictEqual({
            zeroed: { passed: false, verdicts: ['regressed:zero-tolerance'] },
            insignificant: true,
            formatted: [expect.stringContaining('[regressed:zero-tolerance]')],
            overCeiling: { passed: false, verdicts: ['regressed:alloc-ceiling'] },
            overZeroCeiling: { passed: false, verdicts: ['regressed:alloc-ceiling'] },
            uncovered: { passed: false, missing: ['dropped', 'kept [max_bytes_used]'] },
        });
    });

    it('compares series in different time units on one nanosecond scale without rescaling non-time units', () => {
        const baseline = { samples: [1, 1.01, 0.99, 1, 1.01, 0.99], unit: 'ms' } as const;
        const equal = gated(MICRO_POLICY, baseline, { samples: [1000, 1010, 990, 1000, 1010, 990], unit: 'μs' });
        const mismatched = gated(MICRO_POLICY, baseline, { samples: [1, 1.01, 0.99, 1, 1.01, 0.99], unit: 'ops/s' });

        expect({
            equal: verdict(equal),
            units: equal.comparisons.map(({ unit }) => unit),
            slower: verdict(gated(MICRO_POLICY, baseline, { samples: [1200, 1210, 1190, 1200, 1210, 1190], unit: 'us' })),
            mismatchedUnits: mismatched.comparisons.map(({ unit, baselineMedian, candidateMedian }) => ({ unit, baselineMedian, candidateMedian })),
        }).toStrictEqual({
            equal: { passed: true, verdicts: ['unchanged:none'] },
            units: ['ns'],
            slower: { passed: false, verdicts: ['regressed:median-regression'] },
            mismatchedUnits: [{ unit: 'ms', baselineMedian: 1, candidateMedian: 1 }],
        });
    });
});

describe(Suite, () => {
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

describe('ledger', () => {
    it('appends rows below one header without losing prior entries, flattening cell breaks', async ({ workspace }) => {
        const file = join(workspace.root, 'logs/trials.tsv');
        const kept = TrialRow.make({ timestamp: '2026-12-10T00:00:00Z', commit: 'abc1234', benchmark: 'display_eval', baseline: 1000, candidate: 920, decision: 'keep', notes: 'cleaned\twith\nnewline' });
        const sparse = TrialRow.make({ ...kept, commit: 'def5678', decision: 'revert', notes: '' });

        workspace.write({ 'logs/trials.tsv': '   \n' });
        await Runtime(Effect.forEach([kept, sparse], (row) => Ledger.append(TrialRow, file, [row])));

        expect(readFileSync(file, 'utf-8').split('\n')).toStrictEqual(['timestamp\tcommit\tbenchmark\tbaseline\tcandidate\tdecision\tnotes', '2026-12-10T00:00:00Z\tabc1234\tdisplay_eval\t1000\t920\tkeep\tcleaned with newline', '2026-12-10T00:00:00Z\tdef5678\tdisplay_eval\t1000\t920\trevert\t', '']);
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

    it('records a tightened suite and refuses one loosened in another time unit or loosened from zero, leaving the file as it was', async ({ workspace }) => {
        const folder = join(workspace.root, 'baselines/cpp/darwin-arm64');
        const ratchet = new Ratchet({ root: workspace.root });
        const tightened = hotSuite(90, 0);
        workspace.write({ 'baselines/cpp/darwin-arm64/suite.json': hotSuite(100, 0).encode() }).committed();
        await Runtime(ratchet.updateSuite(join(folder, 'suite.json'), tightened));

        await expect(Runtime(ratchet.updateSuite(join(folder, 'suite.json'), hotSuite(0.12, 0, 'us')))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(join(folder, 'suite.json'), hotSuite(90, 1)))).rejects.toThrow(/floor-guard rejected loosened/u);

        await expect(Runtime(Suite.read(join(folder, 'suite.json')))).resolves.toStrictEqual(Option.some(tightened));
    });

    it('clamps unchanged jitter to prior metrics during policy updates while recording improvements and refusing regressions', async ({ workspace }) => {
        const filePath = join(workspace.root, 'baselines/cpp/darwin-arm64/mixed.json');
        const policy = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01, allocToleranceBytes: 64 });
        const ratchet = new Ratchet({ root: workspace.root, policy });
        const steadyBase = {
            cpu_time: { samples: Array.makeBy(30, (index) => 990 + index), unit: 'ns' },
            heap_bytes: allocated(1000),
            throughput: { samples: Array.makeBy(10, (index) => 996 + index), unit: 'ops/s', polarity: 'higher' as const },
        };
        const initial = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(1000, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: steadyBase },
        ]);
        const jittered = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            {
                name: 'steady',
                metrics: {
                    cpu_time: { samples: Array.makeBy(30, (index) => 995 + index), unit: 'ns' },
                    heap_bytes: allocated(1010),
                    throughput: { samples: Array.makeBy(10, (index) => 991 + index), unit: 'ops/s', polarity: 'higher' },
                },
            },
            { name: 'added', metrics: { cpu_time: { samples: Array.replicate(500, 10), unit: 'ns' } } },
        ]);
        const regressedMedian = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: { ...steadyBase, cpu_time: { samples: Array.makeBy(30, (index) => 1240 + index), unit: 'ns' } } },
        ]);
        const regressedTail = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: { ...steadyBase, cpu_time: { samples: [...Array.makeBy(24, (index) => 986 + index), 1450, 1500, 1550, 1600, 1650, 1700], unit: 'ns' } } },
        ]);
        const regressedZero = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: [...Array.replicate(0, 9), 1], budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: steadyBase },
        ]);
        workspace.write({ 'baselines/cpp/darwin-arm64/mixed.json': initial.encode() }).committed();

        const updated = await Runtime(ratchet.updateSuite(filePath, jittered));

        await expect(Runtime(ratchet.updateSuite(filePath, regressedMedian))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(filePath, regressedTail))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(filePath, regressedZero))).rejects.toThrow(/floor-guard rejected loosened/u);

        const stored = await Runtime(Suite.read(filePath));

        expect({
            retained: updated.retained,
            stored: Option.map(stored, ({ benchmarks }) => benchmarks.map(({ name, metrics }) => [name, Record.map(metrics, ({ samples }) => Sample.of(samples).median)] as const)),
        }).toStrictEqual({
            retained: ['steady [cpu_time]', 'steady [heap_bytes]', 'steady [throughput]'],
            stored: Option.some([
                ['fast', { cpu_time: 750, allocs_per_iter: 0 }],
                ['steady', { cpu_time: 1004.5, heap_bytes: 1000, throughput: 1000.5 }],
                ['added', { cpu_time: 500 }],
            ]),
        });
    });
});

describe('gate', () => {
    it('records the first complete run as its baseline, then compares, logs each comparison, and refuses a regression', async ({ workspace }) => {
        const checked = (candidate: Suite, updateBaseline = false) => Runtime(BenchGate.open({ root: workspace.root, ecosystem: 'cpp', suite: 'unit', baselinesDir: 'baselines', ledgerPath: 'ledger/decision.tsv', updateBaseline, alpha: 0.05, minDeltaRatio: 0.05 }).pipe(Effect.flatMap(({ check }) => check(candidate))));
        const stored = () => Runtime(Suite.read(Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'cpp', suite: 'unit' }))).then(Option.map(Struct.get('benchmarks')));
        await checked(hotSuite(1000, 0));
        const first = await stored();
        await checked(hotSuite(800, 0));

        await expect(checked(hotSuite(1300, 0))).rejects.toThrow(/regressed:median-regression/u);

        const held = await stored();
        await checked(hotSuite(800, 0), true);

        expect({
            first,
            held,
            updated: await stored(),
            decisions: readFileSync(join(workspace.root, 'ledger/decision.tsv'), 'utf-8')
                .split('\n')
                .flatMap((line) => Array.fromNullishOr(line.split('\t')[9])),
        }).toStrictEqual({
            first: Option.some(hotSuite(1000, 0).benchmarks),
            held: first,
            decisions: ['decision', 'keep', 'unchanged', 'revert', 'unchanged'],
            updated: Option.some(hotSuite(800, 0).benchmarks),
        });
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
