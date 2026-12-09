import { existsSync, globSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { pid } from 'node:process';
import { pathToFileURL } from 'node:url';
import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { readJsonFile } from '@nx/devkit';
import { buildPackageJsonPatterns, buildPackageJsonWorkspacesMatcher, type PackageJson } from '@nx/devkit/internal';
import { playwright } from '@vitest/browser-playwright';
import { Boolean, Duration, Function, Match, Predicate } from 'effect';
import { defaultExclude, defineConfig, type TestProjectInlineConfiguration } from 'vitest/config';
import type { BrowserConfigOptions, Vite } from 'vitest/node';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BROWSER = '**/*.browser.test.ts';
const WORKERS = '**/*.workers.test.ts';
const ARTIFACTS = join(import.meta.dirname, '.artifacts/vitest');
const LIMIT = Duration.toMillis(Duration.minutes(15));

// --- [OPERATIONS] ----------------------------------------------------------------------

const bounded: Vite.Plugin = {
    name: 'process-timeout',
    configureVitest: ({
        vitest: {
            config: { inspector },
        },
        project,
    }) => {
        Boolean.match(inspector.enabled !== true && !inspector.openInMainProcess, {
            onFalse: Function.constVoid,
            onTrue: () => {
                Object.assign(project.config, { execArgv: [...project.config.execArgv, `--process-timeout=${2 * LIMIT}ms`, '--process-timeout-worker-stacks'] });
            },
        });
    },
};

const patterns = buildPackageJsonPatterns(import.meta.dirname, (file: string) => readJsonFile<PackageJson>(join(import.meta.dirname, file)));

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    test: {
        allowOnly: false,
        testTimeout: LIMIT,
        hookTimeout: LIMIT,
        restoreMocks: true,
        restoreRandom: true,
        unstubEnvs: true,
        unstubGlobals: true,
        execArgv: ['--disable-warning=ExperimentalWarning'],
        experimental: { traceTimeline: true },
        chaiConfig: { includeStack: true, truncateThreshold: 0 },
        attachmentsDir: join(ARTIFACTS, 'attachments'),
        silent: 'passed-only',
        projects: globSync(patterns.positive, { cwd: import.meta.dirname, exclude: ['**/node_modules/**', '**/.*/**'] })
            .filter(Predicate.and((file: string) => file !== 'package.json' && !existsSync(join(import.meta.dirname, dirname(file), 'vitest.config.ts')), buildPackageJsonWorkspacesMatcher(patterns)))
            .flatMap((file): TestProjectInlineConfiguration[] => {
                const root = dirname(file);
                const { name, devDependencies = {}, peerDependencies = {} } = readJsonFile<PackageJson>(join(import.meta.dirname, file));
                const test = { name, env: { CI: 'false', ...(('nx' in devDependencies || '@nx/devkit' in devDependencies) && { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: '.nx/workspace-data' }) } };
                return 'vitest' in peerDependencies
                    ? []
                    : Match.value(devDependencies).pipe(
                          Match.when({ '@vitest/browser-playwright': Match.string }, () => {
                              const cwd = join(import.meta.dirname, root);
                              const hasBrowser = globSync(BROWSER, { cwd, exclude: ['**/node_modules/**'] }).length > 0;
                              const hasNode = globSync('**/*.test.ts', { cwd, exclude: ['**/node_modules/**', BROWSER, WORKERS] }).length > 0;
                              return [
                                  ...(hasNode ? [{ root, plugins: [bounded], test: { ...test, name: hasBrowser ? `${name} node` : name, exclude: [...defaultExclude, BROWSER, WORKERS] } }] : []),
                                  ...(hasBrowser
                                      ? [
                                            {
                                                root,
                                                plugins: globSync('theme.config.ts', { cwd }).map((config) => import(pathToFileURL(join(cwd, config)).href).then(({ default: theme }: { readonly default: { readonly plugin: () => Vite.Plugin } }) => theme.plugin())),
                                                test: {
                                                    ...test,
                                                    name: hasNode ? `${name} browser` : name,
                                                    include: [BROWSER],
                                                    browser: {
                                                        enabled: true,
                                                        provider: playwright(),
                                                        headless: true,
                                                        instances: [{ browser: 'chromium' }],
                                                        locators: { errorFormat: 'aria' },
                                                        screenshotDirectory: join(ARTIFACTS, name, 'screenshots'),
                                                        trace: { mode: 'retain-on-failure', tracesDir: join(ARTIFACTS, name, 'traces', String(pid)) },
                                                    } satisfies BrowserConfigOptions,
                                                },
                                            },
                                        ]
                                      : []),
                              ];
                          }),
                          Match.when({ '@cloudflare/vitest-plugin': Match.string }, () => [
                              { root, plugins: [bounded], test: { ...test, name: `${name} node`, exclude: [...defaultExclude, WORKERS] } },
                              { root, plugins: [cloudflareTest({ config: true })], test: { ...test, name: `${name} workers`, include: [WORKERS] } },
                          ]),
                          Match.when({ vitest: Match.string }, () => [{ root, plugins: [bounded], test: { ...test, exclude: [...defaultExclude, '**/*.spec.ts'] } }]),
                          Match.orElse(() => []),
                      );
            }),
    },
});
