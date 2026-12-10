import type { Mode } from '#/mode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUN_PROFILES = {
    default: { warm: { warmup: 2, minRuns: 10 }, cold: { warmup: 0, minRuns: 5 }, affected: { warmup: 1, minRuns: 5 }, batch: { warmup: 1, minRuns: 5 } },
    smoke: { warm: { warmup: 0, minRuns: 1 }, cold: { warmup: 0, minRuns: 1 }, affected: { warmup: 0, minRuns: 1 }, batch: { warmup: 0, minRuns: 1 } },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runProfile = (mode: typeof Mode.Type) => (mode === 'smoke' ? RUN_PROFILES.smoke : RUN_PROFILES.default);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runProfile };
