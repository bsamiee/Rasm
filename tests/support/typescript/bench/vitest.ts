import { globSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest/config';
import { Duration } from 'effect';
import { defaultExclude, mergeConfig, type TestProjectInlineConfiguration, type ViteUserConfig } from 'vitest/config';

// --- [VALUES] --------------------------------------------------------------------------

const BROWSER_PROVIDER = fileURLToPath(import.meta.resolve('#/browser-provider'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchConfig = (folder: string, { benchmark, provider = fileURLToPath(import.meta.resolve('#/provider.config')) }: { readonly benchmark: string; readonly provider?: string }): ViteUserConfig =>
    mergeConfig(
        vitestConfig(folder, {
            packages: benchmark,
            projects: ({ root, name, cacheDir }) => {
                const browser = {
                    root,
                    cacheDir,
                    server: { headers: { 'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp' } },
                    optimizeDeps: { entries: [BROWSER_PROVIDER] },
                    test: { name: `${name} browser`, include: [], benchmark: { include: ['**/*.browser.bench.ts'], exclude: defaultExclude, provider: BROWSER_PROVIDER }, browser: { enabled: true } },
                } satisfies TestProjectInlineConfiguration;
                const node = {
                    root,
                    cacheDir,
                    test: {
                        name: `${name} node`,
                        include: [],
                        experimental: { viteModuleRunner: false },
                        execArgv: ['--expose-gc', '--experimental-ffi', '--hash-seed=1', '--random-seed=1'],
                        env: { NODE_DISABLE_COMPILE_CACHE: '1' },
                        benchmark: { include: ['**/*.bench.ts'], exclude: [...defaultExclude, ...browser.test.benchmark.include], provider },
                    },
                } satisfies TestProjectInlineConfiguration;
                return [node, browser].filter(({ test }) => globSync(test.benchmark.include, { cwd: root, exclude: test.benchmark.exclude }).length > 0);
            },
        }),
        { test: { testTimeout: Duration.toMillis('10 minutes'), seed: 'bench' } },
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchConfig };
