import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { env, pid } from 'node:process';
import { fileURLToPath } from 'node:url';
import { playwright } from '@vitest/browser-playwright';
import { Record, Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';
import { defaultExclude, mergeConfig, type Plugin, type TestProjectInlineConfiguration, type TestUserConfig, type ViteUserConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ISOLATED = ['nx', '@nx/devkit'];
const LONG = ['testcontainers', '@testcontainers/postgresql', '@testcontainers/clickhouse', '@modelcontextprotocol/conformance', 'selenium-webdriver'];
const BROWSER_BENCHMARKS = '**/*.browser.bench.ts';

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
    const manifest = decodeManifest(readFileSync(join(root, 'package.json'), 'utf-8'));
    const artifacts = join(workspace, '.artifacts/vitest', manifest.name);
    return { ...manifest, root, workspace, artifacts, attachmentsDir: join(artifacts, 'attachments'), cacheDir: join(workspace, '.cache/vite', manifest.name), vitestCacheDir: join(workspace, '.cache/vitest', manifest.name) };
};

const base = (suite: ReturnType<typeof locate>, test: TestUserConfig, members: readonly ReturnType<typeof locate>[] = []): ViteUserConfig => {
    const attachments = new Map(members.values().map(({ root, attachmentsDir }) => [resolve(root), { attachmentsDir }]));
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
                    Object.assign(config, output, bounded && { execArgv: [...config.execArgv, `--process-timeout=${10 * 60_000}ms`, '--process-timeout-worker-stacks'] });
                },
            },
        ],
        test: {
            name: suite.name,
            exclude: [...defaultExclude, '**/*.spec.ts'],
            allowOnly: false,
            update: 'none',
            testTimeout: 30_000,
            hookTimeout: 30_000,
            restoreMocks: true,
            restoreRandom: true,
            unstubEnvs: true,
            unstubGlobals: true,
            execArgv: ['--disable-warning=ExperimentalWarning'],
            chaiConfig: { includeStack: true, truncateThreshold: 0 },
            attachmentsDir: suite.attachmentsDir,
            outputFile: { json: join(suite.artifacts, 'output.json') },
            fsModuleCachePath: suite.vitestCacheDir,
            silent: 'passed-only',
            env: { CI: 'false' },
            injectCjsGlobals: false,
            ...((env['VITEST_TRACE_TIMELINE'] === 'true' || env['VITEST_TRACE_TIMELINE'] === '1') && { experimental: { traceTimeline: true } }),
            ...test,
        },
    };
};

const chromium = (artifacts: string) => ({
    enabled: true,
    provider: playwright(),
    headless: true,
    instances: [{ browser: 'chromium' as const }],
    locators: { errorFormat: 'aria' as const },
    screenshotDirectory: join(artifacts, 'screenshots'),
    trace: { mode: 'retain-on-failure' as const, tracesDir: join(artifacts, 'traces', String(pid)) },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const vitestConfig = {
    long: {
        testTimeout: 5 * 60_000,
        hookTimeout: 5 * 60_000,
    } satisfies TestUserConfig,
    workspace: (folder: string, mode: { readonly test: string } | { readonly benchmark: string; readonly provider?: string }): ViteUserConfig => {
        const workspace = searchForWorkspaceRoot(folder);
        const suite = locate(workspace, workspace);
        const portable = 'test' in mode;
        const members = globSync(portable ? mode.test : mode.benchmark, { cwd: folder, exclude: [...defaultExclude, '**/.*/**', '**/fixtures/**'] })
            .map((file) => locate(join(folder, dirname(file)), workspace))
            .filter(({ root, devDependencies = {}, peerDependencies = {} }) => 'vitest' in devDependencies && !('vitest' in peerDependencies) && globSync('vitest.config.{ts,js,mts,mjs,cts,cjs}', { cwd: root }).length === 0);
        const projects = portable
            ? members.map(({ root, name, vitestCacheDir, dependencies = {}, devDependencies = {}, nx }): TestProjectInlineConfiguration => {
                  const declares = (dependency: string) => dependency in dependencies || dependency in devDependencies;
                  const nxDriven = ISOLATED.some(declares);
                  const setup = join(root, 'global-setup.ts');
                  const hasSetup = existsSync(setup);
                  return {
                      test: {
                          name,
                          dir: root,
                          fsModuleCachePath: vitestCacheDir,
                          ...(!nxDriven && !hasSetup && nx?.metadata?.vitestIsolate !== true && { pool: 'threads', isolate: false }),
                          ...(nxDriven && { env: { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: '.cache/nx/vitest', NX_CACHE_DIRECTORY: '.cache/nx/vitest/cache' } }),
                          ...(hasSetup && { globalSetup: [setup] }),
                          ...((nxDriven || hasSetup || LONG.some(declares) || nx?.metadata?.vitestLong === true) && vitestConfig.long),
                      },
                  };
              })
            : members.flatMap(({ root, name, artifacts, cacheDir, vitestCacheDir }) => {
                  const node = {
                      root,
                      cacheDir,
                      test: {
                          name: `${name} node`,
                          fsModuleCachePath: vitestCacheDir,
                          include: [],
                          experimental: { viteModuleRunner: false },
                          execArgv: ['--expose-gc', '--hash-seed=1', '--random-seed=1'],
                          env: { NODE_DISABLE_COMPILE_CACHE: '1' },
                          benchmark: { include: ['**/*.bench.ts'], exclude: [...defaultExclude, BROWSER_BENCHMARKS], provider: mode.provider ?? fileURLToPath(import.meta.resolve('#/bench/provider.config')) },
                      },
                  } satisfies TestProjectInlineConfiguration;
                  return globSync(BROWSER_BENCHMARKS, { cwd: root, exclude: defaultExclude }).length === 0
                      ? [node]
                      : [
                            node,
                            {
                                root,
                                cacheDir,
                                test: {
                                    name: `${name} browser`,
                                    fsModuleCachePath: vitestCacheDir,
                                    include: [],
                                    provide: { benchSmoke: env['BENCH_SMOKE'] === '1' },
                                    benchmark: { include: [BROWSER_BENCHMARKS], provider: fileURLToPath(import.meta.resolve('#/bench/browser-provider')) },
                                    browser: chromium(artifacts),
                                },
                            },
                        ];
              });
        return base(suite, { ...(!portable && { seed: 'bench', testTimeout: 600_000, outputFile: { json: join(suite.artifacts, 'bench.json') } }), projects }, members);
    },
    partition: (root: string, parts: (suite: ReturnType<typeof locate>) => Record.ReadonlyRecord<string, TestProjectInlineConfiguration>): ViteUserConfig => {
        const suite = locate(root);
        const declared = parts(suite);
        const owned = Record.values(declared).flatMap(({ test }) => test?.include ?? []);
        const isolated = suite.nx?.metadata?.vitestIsolate === true || ISOLATED.some((dependency) => dependency in (suite.dependencies ?? {}) || dependency in (suite.devDependencies ?? {}));
        return base(suite, {
            projects: Record.collect(declared, (label, project) => {
                const threadable = !isolated && project.test?.browser === undefined && project.test?.globalSetup === undefined && (project.plugins?.length ?? 0) === 0;
                return mergeConfig({ test: { ...(threadable && { pool: 'threads', isolate: false }) } }, mergeConfig(project, { test: { name: `${suite.name} ${label}`, ...(project.test?.include === undefined && { exclude: owned }) } }));
            }),
        });
    },
    withWorkers: (root: string, workers: Plugin, parts: Record.ReadonlyRecord<string, TestProjectInlineConfiguration> = {}): ViteUserConfig => vitestConfig.partition(root, () => mergeConfig({ node: {}, workers: { plugins: [workers], test: { include: ['**/*.workers.test.ts'] } } }, parts)),
    withBrowser: (root: string, vite: Omit<TestProjectInlineConfiguration, 'test'>): ViteUserConfig =>
        vitestConfig.partition(root, ({ artifacts }) => ({
            node: {},
            browser: mergeConfig(vite, {
                optimizeDeps: { include: ['effect/ui/html/testing', 'effect/ui/testing'] },
                test: { include: ['**/*.browser.test.ts'], browser: chromium(artifacts) },
            }),
        })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
