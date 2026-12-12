import { arch, env, execArgv, platform, versions } from 'node:process';
import { calibrateTimerOverhead, hrtimeNowTimestampProvider, mToNs } from 'tinybench';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSmoke = (): boolean => env['BENCH_SMOKE'] === '1';

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchEnvironment = {
    isSmoke,
    profile: () => (isSmoke() ? { time: 0, iterations: 1, warmup: false, warmupIterations: 0, warmupTime: 0 } : { time: 250, iterations: 25, warmup: true, warmupIterations: 8, warmupTime: 100 }),
    measureAllocations: (): boolean => !isSmoke() || env['BENCH_ALLOC'] === '1',
    host: () => ({ platform, arch, nodeVersion: versions.node, v8Version: versions.v8, runtimeFlags: [...execArgv], timerOverheadNs: mToNs(calibrateTimerOverhead(hrtimeNowTimestampProvider)) }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchEnvironment };
