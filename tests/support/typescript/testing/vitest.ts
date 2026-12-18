import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { playwright } from '@vitest/browser-playwright';
import { Duration, Record, Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';
import { defaultExclude, mergeConfig, type Plugin, type TestProjectInlineConfiguration, type ViteUserConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_TIMEOUT = Duration.toMillis('30 seconds');
const LONG_TIMEOUT = Duration.toMillis('5 minutes');
const LONG = { testTimeout: LONG_TIMEOUT, hookTimeout: LONG_TIMEOUT };

// --- [MODELS] --------------------------------------------------------------------------

const Dependencies = Schema.Record(Schema.String, Schema.String);
const decodeManifest = Schema.decodeSync(
    Schema.fromJsonString(
        Schema.Struct({
            name: Schema.NonEmptyString,
            dependencies: Schema.optionalKey(Dependencies),
            devDependencies: Schema.optionalKey(Dependencies),
            peerDependencies: Schema.optionalKey(Dependencies),
            nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ vitestIsolate: Schema.optionalKey(Schema.Boolean), vitestLong: Schema.optionalKey(Schema.Boolean) })) })),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (root: string, workspace = searchForWorkspaceRoot(root)) => {
    const { name, dependencies, devDependencies, peerDependencies = {}, nx } = decodeManifest(readFileSync(join(root, 'package.json'), 'utf-8'));
    const required = Record.keys({ ...dependencies, ...devDependencies });
    const artifacts = join(workspace, '.artifacts', 'vitest', name);
    const cache = process.env['CACHE_DIR'] ?? join(workspace, '.cache');
    return {
        root,
        name,
        artifacts,
        cache,
        attachmentsDir: join(artifacts, 'attachments'),
        cacheDir: join(cache, 'vite', name),
        vitestCacheDir: join(cache, 'vitest', name),
        testable: required.includes('vitest') && !('vitest' in peerDependencies),
        nxDriven: required.some((dependency) => dependency === 'nx' || dependency.startsWith('@nx/')),
        isolated: nx?.metadata?.vitestIsolate === true,
        long: nx?.metadata?.vitestLong === true,
    };
};

const project = ({ artifacts, cache, nxDriven, isolated, long }: ReturnType<typeof locate>, declared: TestProjectInlineConfiguration): TestProjectInlineConfiguration => {
    const { benchmark, browser, globalSetup } = declared.test ?? {};
    const portable = benchmark === undefined;
    return mergeConfig(
        {
            test: {
                ...(portable && !isolated && browser === undefined && globalSetup === undefined && (declared.plugins ?? []).length === 0 && { pool: 'threads', isolate: nxDriven }),
                ...(portable && (long || nxDriven || globalSetup !== undefined) && LONG),
                ...(portable && nxDriven && { env: { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: join(cache, 'nx', 'vitest'), NX_CACHE_DIRECTORY: join(cache, 'nx', 'vitest', 'cache') } }),
                ...(browser !== undefined && { browser: { provider: playwright(), headless: true, instances: [{ browser: 'chromium' }], locators: { errorFormat: 'aria' }, screenshotDirectory: join(artifacts, 'screenshots'), trace: { mode: 'retain-on-failure', tracesDir: join(artifacts, 'traces') } } }),
            },
        } satisfies TestProjectInlineConfiguration,
        declared,
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const vitestConfig = (
    folder: string,
    suites:
        | { readonly packages: string; readonly benchmarks?: (member: ReturnType<typeof locate>) => readonly TestProjectInlineConfiguration[] }
        | { readonly browser?: Omit<TestProjectInlineConfiguration, 'test'>; readonly workers?: Plugin; readonly parts?: Record.ReadonlyRecord<string, TestProjectInlineConfiguration> },
): ViteUserConfig => {
    const workspace = searchForWorkspaceRoot(folder);
    const discovered = 'packages' in suites;
    const benchmarks = discovered ? suites.benchmarks : undefined;
    const suite = locate(discovered ? workspace : folder, workspace);
    const members = discovered
        ? globSync(suites.packages, { cwd: folder, exclude: [...defaultExclude, '**/.*/**', '**/fixtures/**'] })
              .map((file) => locate(join(folder, dirname(file)), workspace))
              .filter(({ root, testable }) => testable && globSync('vitest.config.{ts,js,mts,mjs,cts,cjs}', { cwd: root }).length === 0)
        : [];
    const attachments = new Map(members.map(({ root, attachmentsDir }) => [resolve(root), { attachmentsDir }]));
    const parts: Record.ReadonlyRecord<string, TestProjectInlineConfiguration> = discovered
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
    return {
        root: suite.root,
        cacheDir: suite.cacheDir,
        plugins: [
            {
                name: 'suite-runtime',
                configureVitest: ({
                    project: { config },
                    vitest: {
                        config: { inspector },
                    },
                }) => {
                    const bounded = config.pool === 'forks' && !config.benchmark.enabled && inspector.enabled !== true && !inspector.openInMainProcess;
                    const output = resolve(config.attachmentsDir) === resolve(suite.attachmentsDir) && attachments.get(resolve(config.dir || config.root));
                    const processTimeout = Math.max(config.testTimeout, config.hookTimeout) * 2;
                    Object.assign(config, output, bounded && { execArgv: [...config.execArgv, `--process-timeout=${processTimeout}ms`, '--process-timeout-worker-stacks'] });
                },
            },
        ],
        test: {
            name: suite.name,
            exclude: [...defaultExclude, '**/*.spec.ts'],
            allowOnly: false,
            update: 'none',
            testTimeout: benchmarks === undefined ? BASE_TIMEOUT : LONG_TIMEOUT * 2,
            hookTimeout: BASE_TIMEOUT,
            restoreMocks: true,
            restoreRandom: true,
            unstubEnvs: true,
            unstubGlobals: true,
            execArgv: ['--disable-warning=ExperimentalWarning'],
            chaiConfig: { includeStack: true, truncateThreshold: 0 },
            attachmentsDir: suite.attachmentsDir,
            outputFile: { json: join(suite.artifacts, benchmarks === undefined ? 'output.json' : 'bench.json') },
            fsModuleCachePath: suite.vitestCacheDir,
            silent: 'passed-only',
            env: { CI: 'false' },
            injectCjsGlobals: false,
            experimental: { traceTimeline: true },
            ...(benchmarks !== undefined && { seed: 'bench' }),
            projects: discovered
                ? members.flatMap((member) =>
                      (
                          benchmarks?.(member) ?? [
                              {
                                  test: {
                                      name: member.name,
                                      dir: member.root,
                                      fsModuleCachePath: member.vitestCacheDir,
                                      ...(existsSync(join(member.root, 'global-setup.ts')) && { globalSetup: [join(member.root, 'global-setup.ts')] }),
                                      ...(existsSync(join(member.root, 'setup.ts')) && { setupFiles: [join(member.root, 'setup.ts')] }),
                                  },
                              },
                          ]
                      ).map((declared) => project(member, declared)),
                  )
                : Record.collect(parts, (label, declared) => project(suite, mergeConfig(declared, { test: { name: `${suite.name} ${label}`, ...(declared.test?.include === undefined && { exclude: owned }) } }))),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
