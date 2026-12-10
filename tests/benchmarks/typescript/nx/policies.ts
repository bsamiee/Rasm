import { Policy } from '@rasm/nx/benchmark/policy';

// --- [CONSTANTS] -----------------------------------------------------------------------

const policies = {
    cli: new Policy({
        alpha: 0.05,
        minDeltaRatio: 0.08,
        instructionMinDeltaRatio: 0.01,
        noiseFloorNs: 1_000_000,
        tailRatio: 0.15,
        allocTolerance: 0.05,
        allocToleranceBytes: 4_194_304,
    }),
    micro: new Policy({
        alpha: 0.05,
        minDeltaRatio: 0.05,
        noiseFloorNs: 500,
        tailRatio: 0.1,
        allocTolerance: 0.05,
        allocToleranceBytes: 64,
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { policies };
