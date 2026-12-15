import { Policy } from '@rasm/benchmark/policy';
import { Sample } from '@rasm/benchmark/sample';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Number, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = (typeof Suite.Encoded)['benchmarks'][number]['metrics'][string];

// --- [OPERATIONS] ----------------------------------------------------------------------

const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks']): Suite => Schema.decodeSync(Suite)({ ecosystem: 'cpp', suite: 'unit', benchmarks });

const observed = (rounds: NonNullable<Probe['rounds']>, metadata: Omit<Probe, 'samples' | 'rounds'> = {}): Probe => ({
    ...metadata,
    samples: Array.flatten(rounds),
    rounds,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixtures = {
    micro: new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1 }),
    host: new Policy({ alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 }),
    rounded: Number.round(12),
    compared: (baseline: readonly number[], candidate: readonly number[]) => Sample.of(baseline).compare(Sample.of(candidate)),
    suiteOf,
    observed,
    timing: (rounds: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { wall_ns: observed(rounds, { unit }) } }]),
    storedCounts: (instructions: number, bytes: number, live = 0) =>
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
        ]),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixtures };
