import { arch, env, execArgv, platform, versions } from 'node:process';
import { calibrateTimerOverhead, hrtimeNowTimestampProvider, mToNs } from 'tinybench';

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchEnvironment = {
    collect: (): void => globalThis.gc?.(),
    isSmoke: (): boolean => env['BENCH_SMOKE'] === '1',
    batches: (): string | undefined => env['BENCH_BATCHES'],
    host: () => ({ platform, arch, nodeVersion: versions.node, v8Version: versions.v8, runtimeFlags: [...execArgv], timerOverheadNs: mToNs(calibrateTimerOverhead(hrtimeNowTimestampProvider)) }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchEnvironment };
