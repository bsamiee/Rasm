import { globSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest';
import { defaultExclude, type TestProjectInlineConfiguration, type ViteUserConfig } from 'vitest/config';

// --- [VALUES] --------------------------------------------------------------------------

const BROWSER_PROVIDER = fileURLToPath(import.meta.resolve('#/browser-provider'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchConfig = (folder: string, { benchmark, provider = fileURLToPath(import.meta.resolve('#/provider.config')) }: { readonly benchmark: string; readonly provider?: string }): ViteUserConfig =>
    vitestConfig(folder, {
        packages: benchmark,
        benchmarks: ({ root, name, cacheDir }) => {
            const browser = {
                root,
                cacheDir,
                server: { headers: { 'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp' } },
                optimizeDeps: { entries: [BROWSER_PROVIDER] },
                test: { name: `${name} browser`, include: [], benchmark: { include: ['**/*.browser.bench.ts'], provider: BROWSER_PROVIDER }, browser: { enabled: true } },
            } satisfies TestProjectInlineConfiguration;
            const { include } = browser.test.benchmark;
            return [
                {
                    root,
                    cacheDir,
                    test: {
                        name: `${name} node`,
                        include: [],
                        experimental: { viteModuleRunner: false },
                        execArgv: ['--expose-gc', '--experimental-ffi', '--hash-seed=1', '--random-seed=1'],
                        env: { NODE_DISABLE_COMPILE_CACHE: '1' },
                        benchmark: { include: ['**/*.bench.ts'], exclude: [...defaultExclude, ...include], provider },
                    },
                },
                ...(globSync(include, { cwd: root, exclude: defaultExclude }).length === 0 ? [] : [browser]),
            ];
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchConfig };
