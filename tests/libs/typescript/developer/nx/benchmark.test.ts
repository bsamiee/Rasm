import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { Suite } from '@rasm/nx/benchmark/baseline';
import { Policy } from '@rasm/nx/benchmark/gate';
import { DecisionRow, EvalEntry } from '@rasm/nx/benchmark/ledger';
import { ProfileReport } from '@rasm/nx/benchmark/profile';
import { Ratchet, RelativeOrRange } from '@rasm/nx/benchmark/ratchet';
import { Sample } from '@rasm/nx/benchmark/sample';
import { TaskSpan } from '@rasm/nx/benchmark/trace';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Number, Option, Record, Schema, Struct } from 'effect';
import { describe, expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = (typeof Suite.Encoded)['benchmarks'][number]['metrics'][string];

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const TARGETS = { build: { executor: 'nx:noop', dependsOn: ['^build'] }, check: { executor: '@rasm/nx-typescript:check' } };
const GRAPH: ProjectGraph = {
    nodes: {
        core: { name: 'core', type: 'lib', data: { root: 'libs/core', targets: TARGETS } },
        app: { name: 'app', type: 'app', data: { root: 'apps/app', targets: TARGETS } },
    },
    dependencies: { core: [], app: [{ source: 'app', target: 'core', type: 'static' }] },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const rounded = Number.round(12);

const compared = (baseline: readonly number[], candidate: readonly number[]) => Sample.of(baseline).compare(Sample.of(candidate));

const correlated = (...args: Parameters<typeof Sample.kendallTau>) => {
    const { tau, pairs, valid } = Sample.kendallTau(...args);
    return { tau: rounded(tau), pairs, valid };
};

const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks']): Suite => Schema.decodeSync(Suite)({ ecosystem: 'cpp', suite: 'unit', benchmarks });

const gated = (policy: keyof typeof Policy.presets, baseline: Probe, candidate: Probe) => Policy.of(policy).evaluateSuite(suiteOf([{ name: 'hot', metrics: { probe: baseline } }]), suiteOf([{ name: 'hot', metrics: { probe: candidate } }]));

const shifted = (probe: Probe, shift: number) => gated('cpuMicro', probe, { ...probe, samples: Array.map(probe.samples, (sample) => sample + shift) });

const allocated = (bytes: number): Probe => ({ samples: Array.replicate(bytes, 4), unit: 'bytes', budget: 'ceiling' });

const verdict = ({ passed, comparisons }: ReturnType<Policy['evaluateSuite']>) => ({ passed, verdicts: comparisons.map(({ status, reason }) => `${status}:${reason}`) });

const thresholds = (base: number, tolerancePercentage: number, peakGBps: number) => Formatter.formatJson({ wallClock: { base, tolerancePercentage }, peakGBps });

const hotSuite = (duration: number, allocations: number, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { cpu_time: { samples: Array.replicate(duration, 5), unit }, allocs_per_iter: { samples: [...Array.replicate(0, 19), allocations], budget: 'zero-tolerance' } } }]);

const traceSpan = ({ project, target, ts, dur, tid = 0, batchId }: { readonly project: string; readonly target: string; readonly ts: number; readonly dur: number; readonly tid?: number; readonly batchId?: string }) => ({
    name: `${project}:${target}`,
    ph: 'X',
    pid: 100,
    tid,
    ts,
    dur,
    args: { target: { project, target }, status: 'success', ...(batchId !== undefined && { batchId }) },
});

const analyzed = (options: Omit<Parameters<typeof TaskSpan.analyze>[0], 'graph'>) => Option.map(TaskSpan.analyze({ ...options, graph: GRAPH }), Struct.pick(['criticalPathMs', 'coordinatorOverheadMs', 'batchSiblings']));

const siblings = (...spans: readonly Parameters<typeof traceSpan>[0][]) => Record.fromEntries(TaskSpan.batchSiblings(TaskSpan.extract(spans.map(traceSpan)), { graph: GRAPH }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Sample, () => {
    it('computes exact Mann-Whitney p-values for small tie-free samples and a normal approximation for ties or large products', () => {
        const [ramp, slower] = [Array.makeBy(25, (index) => 100 + index), Array.makeBy(25, (index) => 150 + index)];
        const [disjoint, oneInversion, reversed] = [compared([1, 2, 3, 4], [5, 6, 7, 8]), compared([1, 2, 4], [3, 5, 6]), compared([5, 6, 7, 8], [1, 2, 3, 4])];
        const [tied, large, identical] = [compared([10, 10, 10, 11, 11, 12], [12, 13, 14, 15, 16, 17]), compared(ramp, slower), compared(ramp, ramp)];

        expect({
            disjoint: { ...Struct.pick(disjoint, ['exact', 'u', 'shift', 'cliffsDelta']), pValue: rounded(disjoint.pValue) },
            oneInversion: { ...Struct.pick(oneInversion, ['exact', 'u']), pValue: rounded(oneInversion.pValue) },
            reversed: { ...Struct.pick(reversed, ['exact', 'shift', 'cliffsDelta']), pValue: rounded(reversed.pValue) },
            tied: { exact: tied.exact, significant: tied.pValue > 0 && tied.pValue < 0.05 },
            large: { ...Struct.pick(large, ['exact', 'shift']), significant: large.pValue < 1e-6 },
            identical: Struct.pick(identical, ['exact', 'pValue']),
        }).toStrictEqual({
            disjoint: { exact: true, u: 0, shift: 1, cliffsDelta: 1, pValue: rounded(2 / 70) },
            oneInversion: { exact: true, u: 1, pValue: rounded(4 / 20) },
            reversed: { exact: true, shift: -1, cliffsDelta: -1, pValue: rounded(2 / 70) },
            tied: { exact: false, significant: true },
            large: { exact: false, shift: 1, significant: true },
            identical: { exact: false, pValue: 1 },
        });
    });

    it('matches brute-force pairwise Cliff delta, interpolated quantiles, MAD, and the least-squares trend', () => {
        const [baseline, candidate] = [
            [1, 2, 2, 5, 9],
            [2, 3, 6, 7, 10],
        ] as const;
        const pairwise = Number.sumAll(baseline.flatMap((base) => candidate.map((cand) => Math.sign(cand - base)))) / (baseline.length * candidate.length);

        expect({
            cliffsDelta: rounded(compared(baseline, candidate).cliffsDelta),
            summary: Record.map(Struct.pick(Sample.of([10, 20, 30, 40, 50, 60, 70, 80, 90, 100]).summary(), ['median', 'p90', 'p95', 'mad']), rounded),
            linear: Record.map(Struct.pick(Sample.trend([10, 12.5, 15, 17.5, 20]), ['slope', 'intercept', 'rSquared']), rounded),
            flatSlope: Sample.trend([42, 42, 42, 42]).slope,
        }).toStrictEqual({
            cliffsDelta: rounded(pairwise),
            summary: { median: 55, p90: 91, p95: 95.5, mad: 25 },
            linear: { slope: 2.5, intercept: 10, rSquared: 1 },
            flatSlope: 0,
        });
    });

    it('repeats a seeded bootstrap interval and adjusts p-values by Benjamini-Hochberg', async () => {
        const seeded = Sample.of([100, 102, 99, 101, 103, 98, 100, 104, 101, 99]).bootstrapCI({ iterations: 500, confidence: 0.95, seed: 1337, statistic: (sample) => sample.mean() });
        const delayed = Sample.of([100, 101, 100, 99, 100, 101]).bootstrapDeltaCI(Sample.of([120, 121, 120, 119, 120, 121]), { iterations: 400, seed: 7 });
        const { first, second, delta } = await Effect.runPromise(Effect.all({ first: seeded, second: seeded, delta: delayed }));

        expect({
            repeated: first,
            bracketed: Number.between(first.estimate, { minimum: first.lower, maximum: first.upper }),
            deltaInRange: delta.lower > 15 && delta.upper < 25,
            adjusted: Sample.adjustFdr([0.01, 0.04, 0.03, 0.2]).map(rounded),
        }).toStrictEqual({
            repeated: second,
            bracketed: true,
            deltaInRange: true,
            adjusted: [0.04, rounded(0.16 / 3), rounded(0.16 / 3), 0.2],
        });
    });

    it('keeps empty, non-finite, all-tied, and zero or negative median input finite', async () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity, NEGATIVE_INFINITY: negativeInfinity } = globalThis.Number;
        const facts = ['pValue', 'shift', 'cliffsDelta', 'deltaRatio', 'exact'] as const;
        const { interval, absent } = await Effect.runPromise(Effect.all({ interval: Sample.of([10, nan, 20]).bootstrapCI({ iterations: infinity, confidence: nan, seed: nan }), absent: Sample.of([]).bootstrapDeltaCI(Sample.of([1, 2]), { iterations: nan }) }));

        expect({
            empty: Sample.of([]).summary(),
            filtered: Struct.pick(Sample.of([10, nan, 20, infinity, 30, negativeInfinity]).summary(), ['count', 'min', 'max', 'median']),
            allTied: Struct.pick(compared([7, 7, 7, 7, 7], [7, 7, 7, 7, 7]), facts),
            emptyBaseline: Struct.pick(compared([], [1, 2, 3]), facts),
            negativeZero: compared([0, 0, 0], [-0, -0, -0]).deltaRatio,
            fromZero: compared([0, 0, 0, 0], [5, 5, 5, 5]).deltaRatio,
            belowZero: rounded(compared([-100, -100, -100, -100], [-120, -120, -120, -120]).deltaRatio),
            adjusted: Sample.adjustFdr([0.01, nan, 0.02]).map(rounded),
            interval: { finite: [interval.estimate, interval.lower, interval.upper].every(globalThis.Number.isFinite), iterations: interval.iterations },
            absent: Struct.pick(absent, ['medianDiff', 'lower', 'upper']),
            gapped: Record.map(Struct.pick(Sample.trend([10, nan, 20, infinity, 30]), ['slope', 'intercept', 'rSquared']), rounded),
        }).toStrictEqual({
            empty: { count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 },
            filtered: { count: 3, min: 10, max: 30, median: 20 },
            allTied: { pValue: 1, shift: 0, cliffsDelta: 0, deltaRatio: 0, exact: false },
            emptyBaseline: { pValue: 1, shift: 0, cliffsDelta: 0, deltaRatio: 0, exact: false },
            negativeZero: 0,
            fromZero: 1,
            belowZero: -0.2,
            adjusted: [0.03, 1, 0.03],
            interval: { finite: true, iterations: 1000 },
            absent: { medianDiff: 0, lower: 0, upper: 0 },
            gapped: { slope: 5, intercept: 10, rSquared: 1 },
        });
    });

    it('computes tie-aware Kendall tau-b over finite pairs past the noise floor and holds it to the 0.5 threshold', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity } = globalThis.Number;

        expect({
            tied: correlated([
                [1, 1],
                [2, 2],
                [2, 3],
                [3, 4],
            ]),
            inverted: correlated([
                [1, 40],
                [2, 30],
                [3, 20],
                [4, 10],
            ]),
            denoised: correlated(
                [
                    [10, 10],
                    [10.01, 9.99],
                    [20, 20],
                    [30, 30],
                ],
                { minDeltaProxy: 0.5, minDeltaCanonical: 0.5 },
            ),
            nonFinite: correlated([
                [1, 10],
                [nan, 15],
                [2, 20],
                [infinity, 25],
                [3, 30],
            ]),
            allTied: correlated([
                [5, 5],
                [5, 5],
                [5, 5],
            ]),
        }).toStrictEqual({
            tied: { tau: rounded(5 / Math.sqrt(30)), pairs: 6, valid: true },
            inverted: { tau: -1, pairs: 6, valid: false },
            denoised: { tau: 1, pairs: 5, valid: true },
            nonFinite: { tau: 1, pairs: 3, valid: true },
            allTied: { tau: 0, pairs: 3, valid: false },
        });
    });
});

describe(Policy, () => {
    it('holds shifts under the noise floor or minimum ratio and rejects timing and throughput regressions', () => {
        const steady = { samples: [10_000, 10_010, 9990, 10_000, 10_020, 9980, 10_000, 10_010], unit: 'ns' } as const;

        expect({
            underNoiseFloor: verdict(shifted({ samples: [100, 101, 99, 100, 101, 99, 100, 101], unit: 'ns' }, 20)),
            underMinimumRatio: verdict(shifted(steady, 200)),
            slower: verdict(shifted(steady, 1000)),
            throughputDrop: verdict(shifted({ samples: [1000, 1010, 990, 1005, 995, 1000, 1008, 992], unit: 'ops/s', polarity: 'higher' }, -200)),
        }).toStrictEqual({
            underNoiseFloor: { passed: true, verdicts: ['unchanged:none'] },
            underMinimumRatio: { passed: true, verdicts: ['unchanged:none'] },
            slower: { passed: false, verdicts: ['regressed:median-regression'] },
            throughputDrop: { passed: false, verdicts: ['regressed:median-regression'] },
        });
    });

    it('rejects a tail or stochastic-dominance regression behind an unchanged median, under negative baselines too', () => {
        const steady: Probe = { samples: Array.replicate(1000, 10), unit: 'ns' };
        const bimodal: Probe = { samples: [1000, 1000, 1000, 1000, 1000, 1000, 2600, 2700, 2800, 2900], unit: 'ns' };
        const negative: Probe = { samples: Array.replicate(-100, 10) };
        const tailed = gated('cpuMicro', steady, bimodal);

        expect({
            medians: tailed.comparisons.map(Struct.pick(['deltaRatio', 'shift'])),
            tailed: verdict(tailed),
            strict: verdict(gated('strict', steady, bimodal)),
            negativeTailed: verdict(gated('cpuMicro', negative, { samples: [-100, -100, -100, -100, -100, -100, -80, -80, -80, -80] })),
            negativeWithinTail: verdict(gated('cpuMicro', negative, { samples: [-100, -100, -100, -100, -100, -100, -95, -95, -95, -95] })),
        }).toStrictEqual({
            medians: [{ deltaRatio: 0, shift: 1 }],
            tailed: { passed: false, verdicts: ['regressed:tail-regression'] },
            strict: { passed: false, verdicts: ['regressed:stochastic-dominance'] },
            negativeTailed: { passed: false, verdicts: ['regressed:tail-regression'] },
            negativeWithinTail: { passed: true, verdicts: ['unchanged:none'] },
        });
    });

    it('rejects insignificant zero-tolerance breaches, allocation over the ceiling, missing coverage, and errored candidates', () => {
        const zeroed = gated('cpuMicro', { samples: Array.replicate(0, 6), budget: 'zero-tolerance' }, { samples: [0, 0, 0, 0, 0, 1], budget: 'zero-tolerance' });
        const kept = { name: 'kept', metrics: { cpu_time: { samples: [100, 101, 99, 100], unit: 'ns' } } } as const;
        const covered = suiteOf([
            { name: 'kept', metrics: { ...kept.metrics, max_bytes_used: { samples: [64], unit: 'bytes' } } },
            { ...kept, name: 'dropped' },
        ]);
        const broken = suiteOf([kept, { name: 'broken', metrics: {}, error: 'SkipWithError: OOM' }]);

        expect({
            zeroed: verdict(zeroed),
            insignificant: zeroed.comparisons.every(({ pValue }) => pValue > 0.05),
            formatted: zeroed.regressed.map(Policy.formatComparison),
            overCeiling: verdict(gated('headlessHost', allocated(1000), allocated(1200))),
            overZeroCeiling: verdict(gated('headlessHost', allocated(0), allocated(128))),
            uncovered: Struct.pick(Policy.of('cpuMicro').evaluateSuite(covered, suiteOf([kept])), ['passed', 'missing', 'errored']),
            errored: Struct.pick(Policy.of('cpuMicro').evaluateSuite(suiteOf([kept]), broken), ['passed', 'missing', 'errored']),
        }).toStrictEqual({
            zeroed: { passed: false, verdicts: ['regressed:zero-tolerance'] },
            insignificant: true,
            formatted: [expect.stringContaining('[regressed:zero-tolerance]')],
            overCeiling: { passed: false, verdicts: ['regressed:alloc-ceiling'] },
            overZeroCeiling: { passed: false, verdicts: ['regressed:alloc-ceiling'] },
            uncovered: { passed: false, missing: ['dropped', 'kept [max_bytes_used]'], errored: [] },
            errored: { passed: false, missing: [], errored: [{ benchmark: 'broken', message: 'SkipWithError: OOM' }] },
        });
    });

    it('compares series in different time units on one nanosecond scale', () => {
        const baseline = { samples: [1, 1.01, 0.99, 1, 1.01, 0.99], unit: 'ms' } as const;
        const equal = gated('cpuMicro', baseline, { samples: [1000, 1010, 990, 1000, 1010, 990], unit: 'us' });

        expect({
            equal: verdict(equal),
            units: equal.comparisons.map(({ unit }) => unit),
            slower: verdict(gated('cpuMicro', baseline, { samples: [1200, 1210, 1190, 1200, 1210, 1190], unit: 'us' })),
        }).toStrictEqual({
            equal: { passed: true, verdicts: ['unchanged:none'] },
            units: ['ns'],
            slower: { passed: false, verdicts: ['regressed:median-regression'] },
        });
    });
});

describe(Suite, () => {
    it('resolves host-scoped baseline paths and round-trips atomic writes with no staging residue', async ({ workspace }) => {
        const host = { root: workspace.root, platform: 'darwin', arch: 'arm64' };
        const resolved = Suite.resolvePath({ ...host, ecosystem: 'cpp', suite: 'boundary' });
        const payload = suiteOf([{ name: 'eval', metrics: { cpu_time: { samples: [120, 122, 118, 121], unit: 'ns' } } }]);
        await Runtime(payload.writeAtomic(resolved));

        expect({
            resolved,
            gpuResolved: Suite.resolvePath({ ...host, ecosystem: 'blender', suite: 'darkroom', gpu: 'metal' }),
            loaded: await Runtime(Suite.read(resolved)),
            missing: await Runtime(Suite.read(join(workspace.root, 'nonexistent.json'))),
            files: readdirSync(join(workspace.root, 'tests/benchmarks/baselines/cpp/darwin-arm64')),
        }).toStrictEqual({
            resolved: join(workspace.root, 'tests/benchmarks/baselines/cpp/darwin-arm64/boundary.json'),
            gpuResolved: join(workspace.root, 'tests/benchmarks/baselines/blender/darwin-arm64-metal/darkroom.json'),
            loaded: Option.some(payload),
            missing: Option.none(),
            files: ['boundary.json'],
        });
    });
});

describe(DecisionRow, () => {
    it('appends decisions and evaluations without losing prior rows, cell breaks flattened and trailing empty cells kept', async ({ workspace }) => {
        const [decisions, evaluations] = [join(workspace.root, 'ledger/decision.tsv'), join(workspace.root, 'ledger/EVAL_LEDGER.jsonl')];
        const kept = DecisionRow.make({
            timestamp: '2026-12-10T00:00:00Z',
            commit: 'abc1234',
            suite: 'cpp',
            benchmark: 'display_eval',
            metric: 'cpu_time',
            baseline: 1000,
            candidate: 920,
            delta_pct: -8,
            p_value: 0.004,
            decision: 'keep',
            variable: 'simd-lane',
            notes: 'cleaned\twith\nnewline',
        });
        const sparse = DecisionRow.make({ ...kept, commit: 'def5678', decision: 'revert', variable: '', notes: '' });
        const entry = EvalEntry.make({
            timestamp: '2026-12-10T00:05:00Z',
            commit: 'abc1234',
            suite: 'cpp',
            outcome: 'accepted',
            metrics: { cpu_time: { baseline: 1000, candidate: 920, deltaPct: -8, pValue: 0.004 } },
            kendallTau: 0.82,
            notes: 'clean-room verified',
        });
        const rejected = EvalEntry.make({ ...entry, commit: 'def5678', outcome: 'rejected' });

        await Runtime(Effect.forEach([kept, sparse], (row) => DecisionRow.append(decisions, [row])));
        await Runtime(Effect.forEach([entry, rejected], (row) => EvalEntry.append(evaluations, row)));

        expect({
            decisions: await Runtime(DecisionRow.read(decisions)),
            evaluations: await Runtime(EvalEntry.read(evaluations)),
        }).toStrictEqual({
            decisions: [DecisionRow.make({ ...kept, notes: 'cleaned with newline' }), sparse],
            evaluations: [entry, rejected],
        });
    });

    it('refuses a foreign header and an empty numeric cell', async () => {
        const emptyNumber = `${DecisionRow.header}\n2026-12-10T02:00:00Z\tfedcba9\tts\tparse\tcpu_time\t\t95\t-5\t0.02\tkeep\t\t\n`;
        const refused = await Effect.runPromise(Effect.forEach(['wrong\theader\n1\t2\n', emptyNumber], (text) => Effect.flip(DecisionRow.parseTsv(text, 'decision.tsv'))));

        expect(refused.map(({ reason }) => reason._tag)).toStrictEqual(['Mismatch', 'Undecodable']);
    });
});

describe(Ratchet, () => {
    it('infers polarity from camelCase, acronym, and snake_case metric names and requires paired threshold bounds', () => {
        const higher = ['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_second', 'IPC'];
        const lower = ['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'];
        const paired = { base: 100, tolerancePercentage: 5 };

        expect({
            polarities: Array.groupBy([...higher, ...lower], Ratchet.inferExternalPolarity),
            accepted: [paired, { base: 100 }, { min: 50 }, { min: 50, max: 10 }].filter(Schema.is(RelativeOrRange)),
        }).toStrictEqual({ polarities: { higher, lower }, accepted: [paired] });
    });

    it('accepts tightened thresholds, rolls loosened ones back with their orphans, and records them under force', async ({ workspace }) => {
        const [directory, name] = ['Thresholds/6.4', 'café-bench.p90.json'];
        const guarded = (files: Record.ReadonlyRecord<string, string>, force = false) =>
            Runtime(
                new Ratchet({ root: workspace.root, force }).guardThresholds({
                    directory: join(workspace.root, directory),
                    update: Effect.sync(() => workspace.write(Record.mapKeys(files, (file) => `${directory}/${file}`))),
                }),
            );
        const held = () => Record.fromIterableWith(readdirSync(join(workspace.root, directory)), (file) => [file, readFileSync(join(workspace.root, directory, file), 'utf-8')]);
        const [tightened, loosened] = [thresholds(90, 5, 220), thresholds(150, 10, 150)];
        workspace.write({ [`${directory}/${name}`]: thresholds(100, 5, 200) }).committed();
        await guarded({ [name]: tightened });

        await expect(guarded({ [name]: loosened, 'orphan.p90.json': '{}' })).rejects.toThrow(/floor-guard rejected loosened/u);

        const rolledBack = held();
        await guarded({ [name]: loosened }, true);

        expect({ rolledBack, forced: held() }).toStrictEqual({ rolledBack: { [name]: tightened }, forced: { [name]: loosened } });
    });

    it('records a tightened suite and refuses one loosened in another time unit, loosened from zero, or errored, leaving the file as it was', async ({ workspace }) => {
        const folder = join(workspace.root, 'tests/benchmarks/baselines/cpp/darwin-arm64');
        const ratchet = new Ratchet({ root: workspace.root });
        const tightened = hotSuite(90, 0);
        workspace.write({ 'tests/benchmarks/baselines/cpp/darwin-arm64/suite.json': hotSuite(100, 0).encode() }).committed();
        await Runtime(ratchet.updateSuite(join(folder, 'suite.json'), tightened));

        await expect(Runtime(ratchet.updateSuite(join(folder, 'suite.json'), hotSuite(0.12, 0, 'us')))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(join(folder, 'suite.json'), hotSuite(90, 1)))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(join(folder, 'errored.json'), suiteOf([{ name: 'bad', metrics: {}, error: 'boom' }])))).rejects.toThrow(/floor-guard rejected loosened/u);

        expect({ retained: await Runtime(Suite.read(join(folder, 'suite.json'))), erroredRecorded: existsSync(join(folder, 'errored.json')) }).toStrictEqual({ retained: Option.some(tightened), erroredRecorded: false });
    });
});

describe(ProfileReport, () => {
    it('counts overlapping, nested, and unsorted spans once and drops native, non-finite, and inverted ones', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity } = globalThis.Number;

        expect({
            wallClock: ProfileReport.wallClockMs([
                { startTime: 0, durationMs: 1000, source: 'js' },
                { startTime: 200, durationMs: 400, source: 'js' },
                { startTime: 800, durationMs: 400, source: 'js' },
                { startTime: 1500, durationMs: 200, source: 'js' },
                { startTime: 0, durationMs: 5000, source: 'native' },
            ]),
            merged: ProfileReport.mergeIntervals([
                [50, 100],
                [0, 50],
                [10, 40],
                [100, 100],
                [200, 150],
                [nan, 10],
                [0, infinity],
                [infinity, infinity],
            ]),
        }).toStrictEqual({ wallClock: 1400, merged: [[0, 100]] });
    });

    it('aggregates an NX_PERF_LOGGING directory across the main process and its plugin workers', async ({ workspace }) => {
        workspace.write({
            'perf/100_main.json': Formatter.formatJson({
                pid: 100,
                role: 'main',
                command: 'nx show projects --json',
                timestamp: '2026-12-10T00:00:00Z',
                wallClockMs: 500,
                entries: [
                    { name: 'createProjectGraphAsync', durationMs: 400, startTime: 0, source: 'js' },
                    { name: 'build-project-configs', durationMs: 200, startTime: 100, source: 'js' },
                    { name: 'Load Nx Plugin: @rasm/nx-typescript', durationMs: 30, startTime: 450, source: 'js' },
                    { name: 'workspace_context:hash', durationMs: 12, source: 'native' },
                ],
                gc: { totalMs: 10, majorMs: 3, count: 2 },
                eventLoopDelay: { p50Ms: 1.2, p99Ms: 14.5, maxMs: 22.1 },
            }),
            'perf/101_plugin-worker.json': Formatter.formatJson({
                pid: 101,
                role: 'plugin-worker',
                wallClockMs: 150,
                entries: [{ name: '@rasm/nx-typescript:createNodes', durationMs: 150, startTime: 20, source: 'js' }],
                gc: { totalMs: 4, majorMs: 1, count: 1 },
                eventLoopDelay: { p99Ms: 19.2 },
            }),
        });
        const aggregated = ProfileReport.aggregate(await Runtime(ProfileReport.readDirectory(join(workspace.root, 'perf'))));

        expect(Struct.pick(aggregated, ['jsWallClockMs', 'gcTotalMs', 'gcMajorMs', 'gcCount', 'eldP99Ms', 'pluginsLoad', 'pluginsCreateNodes', 'nativeSpans'])).toStrictEqual({
            jsWallClockMs: 430,
            gcTotalMs: 14,
            gcMajorMs: 4,
            gcCount: 3,
            eldP99Ms: 19.2,
            pluginsLoad: { '@rasm/nx-typescript': 30 },
            pluginsCreateNodes: { '@rasm/nx-typescript': 150 },
            nativeSpans: { 'workspace_context:hash': 12 },
        });
    });
});

describe(TaskSpan, () => {
    it('decodes an NX_PROFILE trace and analyzes its tasks apart, serially, and batched', async ({ workspace }) => {
        const checks = [
            { project: 'core', target: 'check', ts: 1_000_000, dur: 400_000 },
            { project: 'app', target: 'check', ts: 1_450_000, dur: 300_000 },
        ];
        workspace.write({ 'trace.json': Formatter.formatJson([{ name: 'thread_name', ph: 'M', pid: 100, tid: 0, ts: 0, args: { name: 'Group #1' } }, ...checks.map(traceSpan)]) });
        const { events, spans } = Option.getOrThrow(await Runtime(TaskSpan.readFile(join(workspace.root, 'trace.json'))));
        const paired = { 'core:check': ['app:check'], 'app:check': ['core:check'] };

        expect({
            spans: spans.map(Struct.get('name')),
            apart: analyzed({ events }),
            serial: analyzed({ events, nxJson: { parallel: 1 } }),
            batchMode: analyzed({ events, batchMode: true }),
            batchId: analyzed({ events: checks.map((check) => traceSpan({ ...check, batchId: 'b1' })) }),
        }).toStrictEqual({
            spans: ['core:check', 'app:check'],
            apart: Option.some({ criticalPathMs: 400, coordinatorOverheadMs: 350, batchSiblings: {} }),
            serial: Option.some({ criticalPathMs: 400, coordinatorOverheadMs: 0, batchSiblings: {} }),
            batchMode: Option.some({ criticalPathMs: 700, coordinatorOverheadMs: 50, batchSiblings: paired }),
            batchId: Option.some({ criticalPathMs: 700, coordinatorOverheadMs: 50, batchSiblings: paired }),
        });
    });

    it('groups spans overlapping on one thread, merges the siblings of every batch, and skips projects outside the graph', () => {
        expect({
            overlapping: siblings({ project: 'core', target: 'check', ts: 1_000_000, dur: 400_000, tid: 2 }, { project: 'app', target: 'check', ts: 1_200_000, dur: 300_000, tid: 2 }),
            merged: siblings({ project: 'core', target: 'check', ts: 100, dur: 200, batchId: 'b1' }, { project: 'app', target: 'check', ts: 120, dur: 200, batchId: 'b1' }, { project: 'core', target: 'check', ts: 500, dur: -10, batchId: 'b2' }, { project: 'core', target: 'build', ts: 500, dur: 100, batchId: 'b2' }),
            outsideGraph: TaskSpan.analyze({ events: [traceSpan({ project: 'missing', target: 'check', ts: 100, dur: 50 })], graph: GRAPH }),
        }).toStrictEqual({
            overlapping: { 'core:check': ['app:check'], 'app:check': ['core:check'] },
            merged: { 'core:check': ['app:check', 'core:build'], 'app:check': ['core:check'], 'core:build': ['core:check'] },
            outsideGraph: Option.none(),
        });
    });
});
