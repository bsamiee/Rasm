import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname, join, matchesGlob, resolve } from 'node:path';
import process from 'node:process';
import { playwright } from '@vitest/browser-playwright';
import { Duration, Record, Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';
import { defaultExclude, mergeConfig, type Plugin, type TestProjectInlineConfiguration, type ViteUserConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_TIMEOUT = Duration.toMillis('30 seconds');
const DISCOVERY_EXCLUDE = [...defaultExclude, '**/.*/**', '**/fixtures/**'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.Struct({ name: Schema.NonEmptyString }).pipe(Schema.fromJsonString, Schema.decodeSync);
const locate = (root: string, cache: string) => {
    const { name } = decodeManifest(readFileSync(join(root, 'package.json'), 'utf-8'));
    return { root, name, cacheDir: join(cache, 'vite', name) };
};

const browserOutputs = (artifacts: string, declared: TestProjectInlineConfiguration): TestProjectInlineConfiguration =>
    declared.test?.browser === undefined
        ? declared
        : mergeConfig({ test: { browser: { provider: playwright(), headless: true, instances: [{ browser: 'chromium' }], locators: { errorFormat: 'aria' }, screenshotDirectory: join(artifacts, 'screenshots'), trace: { mode: 'retain-on-failure', tracesDir: join(artifacts, 'traces') } } } }, declared);

// --- [COMPOSITION] ---------------------------------------------------------------------

const vitestConfig = (
    folder: string,
    suites:
        | { readonly packages: string; readonly sequential?: string; readonly benchmarks?: (member: ReturnType<typeof locate>) => readonly TestProjectInlineConfiguration[] }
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
                      ...(suites.browser !== undefined && { browser: mergeConfig(suites.browser, { optimizeDeps: { entries: ['**/*.browser.test.ts'] }, test: { include: ['**/*.browser.test.ts'], browser: { enabled: true } } }) }),
                  },
                  suites.parts ?? {},
              );
    const owned = Record.values(parts).flatMap(({ test }) => test?.include ?? []);
    const projects =
        'packages' in suites
            ? globSync(suites.packages, { cwd: folder, exclude: DISCOVERY_EXCLUDE })
                  .map((file) => ({ file, root: join(folder, dirname(file)) }))
                  .filter(({ root }) => globSync('{vitest,vite}.config.{ts,js,mts,mjs,cts,cjs}', { cwd: root }).length === 0 && globSync(benchmarks === undefined ? '**/*.test.ts' : '**/*.bench.ts', { cwd: root, exclude: DISCOVERY_EXCLUDE }).length > 0)
                  .flatMap(({ root, file }) => {
                      const member = locate(root, cache);
                      const globalSetup = join(root, 'global-setup.ts');
                      const setupFiles = join(root, 'setup.ts');
                      const sequential = suites.sequential !== undefined && matchesGlob(file, suites.sequential);
                      const test = { name: member.name, dir: root, ...(existsSync(globalSetup) && { globalSetup }), ...(existsSync(setupFiles) && { setupFiles: [setupFiles] }), ...(sequential && { fileParallelism: false, sequence: { groupOrder: 1 } }) };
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
