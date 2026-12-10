import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vitest/config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        name: '@rasm/bench-libraries',
        root: import.meta.dirname,
        allowOnly: false,
        fileParallelism: false,
        experimental: { viteModuleRunner: false },
        testTimeout: 600_000,
        hookTimeout: 120_000,
        execArgv: ['--expose-gc', '--hash-seed=1', '--random-seed=1'],
        env: { CI: 'false' },
        injectCjsGlobals: false,
        benchmark: {
            include: ['suites/**/*.bench.ts'],
            retainSamples: true,
            provider: fileURLToPath(import.meta.resolve('@rasm/testing/bench/provider.config')),
        },
    },
});
