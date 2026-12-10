import { arch, availableParallelism, cpus, platform } from 'node:os';
import { DateTime, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchmarkHost = Effect.fnUntraced(function* (commit: string) {
    const now = yield* DateTime.now;
    return {
        platform: platform(),
        arch: arch(),
        cpuModel: cpus()[0]?.model ?? 'unknown',
        cpuCores: availableParallelism(),
        commit,
        capturedAt: DateTime.formatIso(now),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchmarkHost };
