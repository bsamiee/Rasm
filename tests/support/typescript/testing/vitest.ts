import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import type { Page } from '@playwright/test';
import { playwright } from '@vitest/browser-playwright';
import { Array, Duration, Effect, Record, Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';
import { defaultExclude, mergeConfig, type Plugin, type TestProjectInlineConfiguration, type ViteUserConfig } from 'vitest/config';
import type { BrowserCommand } from 'vitest/node';
import { containerImages } from '#/container-images';

// --- [VALUES] --------------------------------------------------------------------------

const BASE_TIMEOUT = Duration.toMillis('30 seconds');
const DISCOVERY_EXCLUDE = [...defaultExclude, '**/.*/**', '**/fixtures/**'];
const ENGINES = ['chromium', 'firefox'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.Struct({ name: Schema.NonEmptyString, os: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }).pipe(Schema.fromJsonString, Schema.decodeSync);
const locate = (root: string, cache: string) => {
    const { name, os } = decodeManifest(readFileSync(join(root, 'package.json'), 'utf-8'));
    return { root, name, cacheDir: join(cache, 'vite', 'node_modules', name), supported: os.includes(process.platform) || os.every((system) => system.startsWith('!') && system !== `!${process.platform}`) };
};

const decodeEngines = Schema.decodeUnknownSync(Schema.Array(Schema.Literals([...ENGINES, 'webkit'])));
const browserInstances = (root: string) =>
    Array.union(ENGINES, decodeEngines(globSync('**/*.*.browser.test.ts', { cwd: root, exclude: DISCOVERY_EXCLUDE }).map((file) => file.split('.').at(-4)))).map((browser) => ({ browser, include: [...(Array.contains(ENGINES, browser) ? ['**/+([!.]).browser.test.ts'] : []), `**/*.${browser}.browser.test.ts`] }));

const browserOutputs = (artifacts: string, declared: TestProjectInlineConfiguration): TestProjectInlineConfiguration =>
    declared.test?.browser === undefined
        ? declared
        : mergeConfig(
              {
                  test: {
                      browser: {
                          provider: playwright(),
                          headless: true,
                          instances: declared.test.browser.instances === undefined ? [{ browser: 'chromium' }] : [],
                          commands: { emulateMedia: (({ page }, features) => page.emulateMedia(features)) satisfies BrowserCommand<Parameters<Page['emulateMedia']>> },
                          locators: { errorFormat: 'aria' },
                          screenshotDirectory: join(artifacts, 'screenshots'),
                      },
                  },
              },
              declared,
          );

const vitestConfig = (
    folder: string,
    suites:
        | { readonly packages: string; readonly benchmarks?: (member: ReturnType<typeof locate>) => readonly TestProjectInlineConfiguration[] }
        | { readonly browser?: Omit<TestProjectInlineConfiguration, 'test'>; readonly workers?: Plugin; readonly parts?: Record.ReadonlyRecord<string, TestProjectInlineConfiguration> },
): ViteUserConfig => {
    const workspace = searchForWorkspaceRoot(folder);
    const cache = resolve(workspace, process.env['CACHE_DIR'] ?? '.cache');
    const artifacts = resolve(workspace, process.env['ARTIFACTS_DIR'] ?? '.artifacts', 'vitest');
    const suite = locate('packages' in suites ? workspace : folder, cache);
    const output = join(artifacts, suite.name);
    const benchmarks = 'packages' in suites ? suites.benchmarks : undefined;
    const parts: Record.ReadonlyRecord<string, TestProjectInlineConfiguration> =
        'packages' in suites
            ? {}
            : mergeConfig(
                  {
                      ...((suites.browser !== undefined || suites.workers !== undefined) && { node: {} }),
                      ...(suites.workers !== undefined && { workers: { plugins: [suites.workers], test: { include: ['**/*.workers.test.ts'] } } }),
                      ...(suites.browser !== undefined && { browser: mergeConfig(suites.browser, { optimizeDeps: { entries: ['**/*.browser.test.ts'], force: true }, test: { include: ['**/*.browser.test.ts'], browser: { enabled: true, instances: browserInstances(suite.root) } } }) }),
                  },
                  suites.parts ?? {},
              );
    const owned = Record.values(parts).flatMap(({ test }) => test?.include ?? []);
    const projects =
        'packages' in suites
            ? globSync(suites.packages, { cwd: folder, exclude: DISCOVERY_EXCLUDE })
                  .map((file) => join(folder, dirname(file)))
                  .filter((root) => globSync('{vitest,vite}.config.{ts,js,mts,mjs,cts,cjs}', { cwd: root }).length === 0 && globSync(benchmarks === undefined ? '**/*.test.ts' : '**/*.bench.ts', { cwd: root, exclude: DISCOVERY_EXCLUDE }).length > 0)
                  .map((root) => locate(root, cache))
                  .filter(({ supported }) => supported)
                  .flatMap((member) => {
                      const { root } = member;
                      const globalSetup = join(root, 'global-setup.ts');
                      const setupFiles = join(root, 'setup.ts');
                      const test = { name: member.name, dir: root, ...(existsSync(globalSetup) && { globalSetup }), ...(existsSync(setupFiles) && { setupFiles: [setupFiles] }) };
                      return (benchmarks?.(member) ?? [{ test }]).map((declared) => browserOutputs(join(artifacts, member.name), declared));
                  })
            : Record.collect(parts, (label, declared) => browserOutputs(output, mergeConfig(declared, { test: { name: `${suite.name} ${label}`, ...(declared.test?.include === undefined && { exclude: owned }) } })));
    return {
        root: suite.root,
        cacheDir: suite.cacheDir,
        test: {
            name: suite.name,
            exclude: [...defaultExclude, '**/*.spec.ts'],
            allowOnly: false,
            update: 'none',
            testTimeout: benchmarks === undefined ? BASE_TIMEOUT : Duration.toMillis('10 minutes'),
            hookTimeout: BASE_TIMEOUT,
            restoreMocks: true,
            restoreRandom: true,
            unstubEnvs: true,
            unstubGlobals: true,
            chaiConfig: { includeStack: true, truncateThreshold: 0 },
            attachmentsDir: join(output, 'attachments'),
            fsModuleCachePath: join(cache, 'vitest', suite.name),
            silent: 'passed-only',
            injectCjsGlobals: false,
            experimental: { traceTimeline: true },
            ...(benchmarks !== undefined && { seed: 'bench' }),
            ...(projects.length > 0 && { projects }),
            ...('packages' in suites && projects.length === 0 && { include: [] }),
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

process.env['RYUK_CONTAINER_IMAGE'] ??= containerImages.ryuk;

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
