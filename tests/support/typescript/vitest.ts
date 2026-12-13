import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { env, pid } from 'node:process';
import { fileURLToPath } from 'node:url';
import { playwright } from '@vitest/browser-playwright';
import { Record, Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';
import { defaultExclude, mergeConfig, type Plugin, type TestProjectInlineConfiguration, type TestUserConfig, type ViteUserConfig } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const decodeManifest = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (root: string) => {
    const workspace = searchForWorkspaceRoot(root);
    const { name } = decodeManifest(readFileSync(join(root, 'package.json'), 'utf-8'));
    return { root, name, workspace, artifacts: join(workspace, '.artifacts/vitest', name) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const vitestConfig = {
    bounded: {
        name: 'process-timeout',
        configureVitest: ({
            vitest: {
                config: { inspector },
            },
            project,
        }) => {
            Object.assign(
                project.config,
                project.config.pool === 'forks' && !project.config.benchmark.enabled && inspector.enabled !== true && !inspector.openInMainProcess
                    ? { execArgv: [...project.config.execArgv, `--process-timeout=${10 * 60_000}ms`, '--process-timeout-worker-stacks'] }
                    : {},
            );
        },
    } satisfies Plugin,
    long: {
        testTimeout: 5 * 60_000,
        hookTimeout: 5 * 60_000,
    } satisfies TestUserConfig,
    base: (root: string, config: (suite: ReturnType<typeof locate>) => ViteUserConfig): ViteUserConfig => {
        const suite = locate(root);
        return mergeConfig(
            {
                root,
                cacheDir: join(suite.workspace, '.cache/vite', suite.name),
                plugins: [vitestConfig.bounded],
                test: {
                    name: suite.name,
                    exclude: [...defaultExclude, '**/*.spec.ts'],
                    allowOnly: false,
                    testTimeout: 30_000,
                    hookTimeout: 30_000,
                    restoreMocks: true,
                    restoreRandom: true,
                    unstubEnvs: true,
                    unstubGlobals: true,
                    execArgv: ['--disable-warning=ExperimentalWarning'],
                    chaiConfig: { includeStack: true, truncateThreshold: 0 },
                    attachmentsDir: join(suite.artifacts, 'attachments'),
                    fsModuleCachePath: join(suite.workspace, '.cache/vitest'),
                    silent: 'passed-only',
                    env: { CI: 'false' },
                    injectCjsGlobals: false,
                    experimental: { traceTimeline: true },
                },
            } satisfies ViteUserConfig,
            config(suite),
        );
    },
    benchmark: (root: string, include: readonly string[]): ViteUserConfig => {
        const sampling = {
            seed: 'bench',
            fileParallelism: false,
            experimental: { viteModuleRunner: false },
            testTimeout: 600_000,
            hookTimeout: 120_000,
            execArgv: ['--expose-gc', '--hash-seed=1', '--random-seed=1'],
            env: { NODE_DISABLE_COMPILE_CACHE: '1' },
            provide: { benchSmoke: env['BENCH_SMOKE'] === '1' },
        } satisfies TestUserConfig;
        return vitestConfig.partition(root, ({ artifacts }) => ({
            node: { test: { ...sampling, benchmark: { include: [...include], exclude: ['**/*.browser.bench.ts'], provider: fileURLToPath(import.meta.resolve('#/bench/provider')) } } },
            browser: {
                test: {
                    ...sampling,
                    include: [],
                    benchmark: { include: ['**/*.browser.bench.ts'], provider: fileURLToPath(import.meta.resolve('#/bench/browser-provider')) },
                    browser: vitestConfig.chromium(artifacts),
                },
            },
        }));
    },
    chromium: (artifacts: string) => ({
        enabled: true,
        provider: playwright(),
        headless: true,
        instances: [{ browser: 'chromium' as const }],
        locators: { errorFormat: 'aria' as const },
        screenshotDirectory: join(artifacts, 'screenshots'),
        trace: { mode: 'retain-on-failure' as const, tracesDir: join(artifacts, 'traces', String(pid)) },
    }),
    partition: (root: string, parts: (suite: ReturnType<typeof locate>) => Record.ReadonlyRecord<string, TestProjectInlineConfiguration>): ViteUserConfig =>
        vitestConfig.base(root, (suite) => {
            const declared = parts(suite);
            const owned = Record.values(declared).flatMap(({ test }) => test?.include ?? []);
            return {
                test: {
                    projects: Record.collect(declared, (label, project) => mergeConfig(project, { test: { name: `${suite.name} ${label}`, ...(project.test?.include === undefined && { exclude: owned }) } })),
                },
            };
        }),
    withWorkers: (root: string, workers: Plugin, parts: Record.ReadonlyRecord<string, TestProjectInlineConfiguration> = {}): ViteUserConfig =>
        vitestConfig.partition(root, () => ({ node: {}, workers: { plugins: [workers], test: { include: ['**/*.workers.test.ts'] } }, ...parts })),
    withBrowser: (root: string, vite: Omit<TestProjectInlineConfiguration, 'test'>): ViteUserConfig =>
        vitestConfig.partition(root, ({ artifacts }) => ({
            node: {},
            browser: {
                ...vite,
                test: {
                    include: ['**/*.browser.test.ts'],
                    browser: vitestConfig.chromium(artifacts),
                },
            },
        })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
