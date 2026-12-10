import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        name: '@rasm/bench-nx',
        root: import.meta.dirname,
        pool: 'forks',
        isolate: true,
        maxWorkers: 1,
        fileParallelism: false,
        testTimeout: 30_000,
        execArgv: ['--expose-gc', '--hash-seed=1', '--random-seed=1', '--disable-warning=ExperimentalWarning'],
        env: { CI: 'false', NX_DAEMON: 'false', NX_TUI: 'false', NX_NO_CLOUD: 'true' },
        injectCjsGlobals: false,
        benchmark: {
            include: ['micro/**/*.bench.ts'],
            retainSamples: true,
            provider: fileURLToPath(import.meta.resolve('@rasm/testing/nx/micro-provider.config')),
        },
    },
});
