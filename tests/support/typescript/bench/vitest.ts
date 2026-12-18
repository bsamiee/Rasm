import { globSync } from 'node:fs';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest';
import { defaultExclude, type ViteUserConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BROWSER_BENCHMARKS = '**/*.browser.bench.ts';
const BROWSER_PROVIDER = fileURLToPath(import.meta.resolve('#/browser-provider'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const benchConfig = (folder: string, { benchmark, provider = fileURLToPath(import.meta.resolve('#/provider.config')) }: { readonly benchmark: string; readonly provider?: string }): ViteUserConfig =>
    vitestConfig(folder, {
        packages: benchmark,
        benchmarks: ({ root, name, cacheDir, vitestCacheDir }) => [
            {
                root,
                cacheDir,
                test: {
                    name: `${name} node`,
                    fsModuleCachePath: vitestCacheDir,
                    include: [],
                    experimental: { viteModuleRunner: false },
                    execArgv: ['--expose-gc', '--hash-seed=1', '--random-seed=1'],
                    env: { NODE_DISABLE_COMPILE_CACHE: '1' },
                    benchmark: { include: ['**/*.bench.ts'], exclude: [...defaultExclude, BROWSER_BENCHMARKS], provider },
                },
            },
            ...(globSync(BROWSER_BENCHMARKS, { cwd: root, exclude: defaultExclude }).length === 0
                ? []
                : [
                      {
                          root,
                          cacheDir,
                          optimizeDeps: { entries: [BROWSER_PROVIDER] },
                          test: { name: `${name} browser`, fsModuleCachePath: vitestCacheDir, include: [], provide: { benchSmoke: process.env['BENCH_SMOKE'] === '1' }, benchmark: { include: [BROWSER_BENCHMARKS], provider: BROWSER_PROVIDER }, browser: { enabled: true } },
                      },
                  ]),
        ],
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchConfig };
