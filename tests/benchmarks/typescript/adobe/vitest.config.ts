import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        name: '@rasm/bench-adobe',
        allowOnly: false,
        restoreMocks: true,
        restoreRandom: true,
        unstubEnvs: true,
        unstubGlobals: true,
        execArgv: ['--disable-warning=ExperimentalWarning'],
        env: { CI: 'false' },
        injectCjsGlobals: false,
        pool: 'forks',
        isolate: true,
        maxWorkers: 1,
        fileParallelism: false,
        testTimeout: 600_000,
        hookTimeout: 600_000,
        benchmark: {
            include: ['suites/**/*.bench.ts'],
            retainSamples: true,
            provider: fileURLToPath(import.meta.resolve('@rasm/testing/adobe/host-provider.config')),
        },
    },
});
