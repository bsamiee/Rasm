import { availableParallelism, cpus } from 'node:os';
import { arch, env, execArgv, platform, versions } from 'node:process';
import { Schema } from 'effect';
import { calibrateTimerOverhead, hrtimeNowTimestampProvider, mToNs } from 'tinybench';

// --- [MODELS] --------------------------------------------------------------------------

const RunProfile = Schema.Struct({
    time: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    iterations: Schema.Int.check(Schema.isGreaterThan(0)),
    warmup: Schema.Boolean,
    warmupIterations: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
    warmupTime: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSmoke = (): boolean => env['BENCH_SMOKE'] === '1';

const BenchEnvironment = {
    isSmoke,
    profile: () => RunProfile.make(isSmoke() ? { time: 0, iterations: 1, warmup: false, warmupIterations: 0, warmupTime: 0 } : { time: 250, iterations: 25, warmup: true, warmupIterations: 8, warmupTime: 100 }),
    measureAllocations: (): boolean => !isSmoke() || env['BENCH_ALLOC'] === '1',
    host: () => ({
        platform,
        arch,
        cpuModel: cpus()[0]?.model ?? 'unknown',
        cpuCores: availableParallelism(),
        nodeVersion: versions.node,
        v8Version: versions.v8,
        runtimeFlags: [...execArgv],
        timerOverheadNs: mToNs(calibrateTimerOverhead(hrtimeNowTimestampProvider)),
        gcExposed: typeof globalThis.gc === 'function',
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchEnvironment };
