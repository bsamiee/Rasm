import { globSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest';
import { defaultExclude, type ViteUserConfig } from 'vitest/config';
import { BenchEnvironment } from '#/environment';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BROWSER_BENCHMARKS = '**/*.browser.bench.ts';

// --- [COMPOSITION] ---------------------------------------------------------------------

const benchConfig = (folder: string, { benchmark, provider = fileURLToPath(import.meta.resolve('#/provider.config')) }: { readonly benchmark: string; readonly provider?: string }): ViteUserConfig =>
    vitestConfig.workspace(folder, {
        benchmark,
        projects: ({ root, name, artifacts, cacheDir, vitestCacheDir }) => [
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
                          test: {
                              name: `${name} browser`,
                              fsModuleCachePath: vitestCacheDir,
                              include: [],
                              provide: { benchSmoke: BenchEnvironment.isSmoke() },
                              benchmark: { include: [BROWSER_BENCHMARKS], provider: fileURLToPath(import.meta.resolve('#/browser-provider')) },
                              browser: vitestConfig.chromium(artifacts),
                          },
                      },
                  ]),
        ],
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchConfig };
