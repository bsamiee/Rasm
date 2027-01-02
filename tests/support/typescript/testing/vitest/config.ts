import { existsSync, globSync, readFileSync, realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, matchesGlob, resolve } from 'node:path';
import process from 'node:process';
import type { Page } from '@playwright/test';
import { playwright } from '@vitest/browser-playwright';
import { Duration, Effect, Predicate, Record, Schema } from 'effect';
import { normalizePath, type Plugin, searchForWorkspaceRoot } from 'vite';
import { defaultExclude, mergeConfig, type TestProjectInlineConfiguration, type ViteUserConfig } from 'vitest/config';
import type { BrowserCommand } from 'vitest/node';
import manifest from '#/package.json' with { type: 'json' };
import { clipboardTurns } from '#/vitest/clipboard-turns';
import { unexpectedOutput } from '#/vitest/unexpected-output';

// --- [VALUES] --------------------------------------------------------------------------

const BASE_TIMEOUT = Duration.toMillis('30 seconds');
const BROWSER_SUFFIX = '.browser.test.ts';
const CONTAINER_TIMEOUT = Duration.toMillis('5 minutes');
const DISCOVERY_EXCLUDE = [...defaultExclude, '**/.*/**', '**/fixtures/**'];
const ENGINES = ['chromium', 'firefox', 'webkit'] as const;
const EXCLUDE = [...defaultExclude, '**/*.spec.ts'];
const RENDERS = /\bTestHost\b[^;]+\bfrom 'effect\/ui\/testing'/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.Struct({
    name: Schema.NonEmptyString,
    os: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
    devDependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    imports: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}).pipe(Schema.fromJsonString, Schema.decodeSync);

const locate = (root: string, cache: string) => {
    const manifestFile = join(root, 'package.json');
    const { name, os, devDependencies, imports } = decodeManifest(readFileSync(manifestFile, 'utf-8'));
    const setupModules = (module: string) => {
        const specifier = `#/${module}`;
        return specifier in imports ? [createRequire(manifestFile).resolve(specifier)] : [join(root, `${module}.ts`)].filter(existsSync);
    };
    return {
        root,
        name,
        cacheDir: join(cache, 'vite', 'node_modules', name),
        globalSetup: setupModules('global-setup'),
        setupFiles: setupModules('setup'),
        startsContainers: Record.keys(devDependencies).some((dependency) => /^(?:@testcontainers\/|testcontainers$)/v.test(dependency)),
        supported: os.includes(process.platform) || os.every((system) => system.startsWith('!') && system !== `!${process.platform}`),
    };
};

const suiteProjects = ({ root, name, cacheDir, globalSetup, setupFiles, startsContainers }: ReturnType<typeof locate>, { node = {}, browser: page = {}, workers, ...others }: Readonly<Record<string, TestProjectInlineConfiguration>> = {}): readonly TestProjectInlineConfiguration[] => {
    const sources = globSync('**/*.ts', { cwd: root, exclude: DISCOVERY_EXCLUDE });
    const files = sources.filter((file) => file.endsWith('.test.ts'));
    const hosted: Readonly<Record<string, TestProjectInlineConfiguration>> = {
        ...others,
        ...(files.some((file) => file.endsWith(BROWSER_SUFFIX)) && {
            browser: mergeConfig(
                {
                    root,
                    cacheDir,
                    optimizeDeps: { force: true, entries: ['**/*.worker.ts'] },
                    test: { include: [`**/*${BROWSER_SUFFIX}`], browser: { enabled: true, instances: ENGINES.map((browser) => ({ browser, exclude: [...EXCLUDE, ...ENGINES.filter((other) => other !== browser).map((other) => `**/!(*.${browser}).${other}${BROWSER_SUFFIX}`)] })) } },
                },
                page,
            ),
        }),
        ...(workers !== undefined && { workers: mergeConfig({ test: { include: ['**/*.workerd.test.ts'] } }, workers) }),
    };
    const exclude = Record.values(hosted).flatMap(({ test }) => test?.include ?? []);
    const suites = files.filter((file) => !exclude.some((pattern) => matchesGlob(file, pattern)));
    const shared = mergeConfig({ test: { name, dir: root, exclude, globalSetup, setupFiles, ...(startsContainers && { testTimeout: CONTAINER_TIMEOUT, hookTimeout: CONTAINER_TIMEOUT }) } }, node);
    return [
        ...(suites.length > 0 ? [shared] : []),
        ...(sources.some((file) => RENDERS.test(readFileSync(join(root, file), 'utf-8'))) ? [mergeConfig(shared, { test: { name: `${name} rendering last`, include: suites, env: { EFFECT_UI_TEST_FLUSH: 'last' } } })] : []),
        ...Record.collect(hosted, (label, project) => mergeConfig(project, { test: { name: `${name} ${label}` } })),
    ];
};

const withBrowserDefaults = (artifacts: string, project: TestProjectInlineConfiguration): TestProjectInlineConfiguration =>
    project.test?.browser === undefined
        ? project
        : mergeConfig(
              {
                  plugins: [linkedFiles],
                  test: {
                      browser: {
                          provider: playwright(),
                          headless: true,
                          instances: project.test.browser.instances === undefined ? [{ browser: 'chromium' }] : [],
                          commands: { ...clipboardTurns, emulateMedia: (({ page }, features) => page.emulateMedia(features)) satisfies BrowserCommand<Parameters<Page['emulateMedia']>> },
                          locators: { errorFormat: 'aria' },
                          screenshotDirectory: join(artifacts, 'screenshots'),
                          trace: { mode: 'off', tracesDir: join(artifacts, 'traces') },
                      },
                  },
              },
              project,
          );

const vitestConfig = (folder: string, suites: { readonly packages: string; readonly projects?: (member: ReturnType<typeof locate>) => readonly TestProjectInlineConfiguration[] } | { readonly projects: NonNullable<Parameters<typeof suiteProjects>[1]> }): ViteUserConfig => {
    const workspace = searchForWorkspaceRoot(folder);
    const cache = resolve(workspace, process.env['CACHE_DIR'] ?? '.cache/.build');
    const artifacts = resolve(workspace, process.env['ARTIFACTS_DIR'] ?? '.artifacts', 'vitest');
    const suite = locate('packages' in suites ? workspace : folder, cache);
    const members =
        'packages' in suites
            ? globSync(suites.packages, { cwd: folder, exclude: DISCOVERY_EXCLUDE })
                  .map((file) => join(folder, dirname(file)))
                  .filter((root) => globSync('{vitest,vite}.config.{ts,js,mts,mjs,cts,cjs}', { cwd: root }).length === 0)
                  .map((root) => locate(root, cache))
                  .filter(({ supported }) => supported)
            : [suite];
    const configure = 'packages' in suites ? (suites.projects ?? suiteProjects) : (member: ReturnType<typeof locate>) => suiteProjects(member, suites.projects);
    const projects = members.flatMap((member) => configure(member).map((project) => withBrowserDefaults(join(artifacts, member.name), project)));
    return {
        root: suite.root,
        cacheDir: suite.cacheDir,
        ...(!Predicate.isFunction(suites.projects) && { plugins: [unexpectedOutput] }),
        test: {
            name: suite.name,
            exclude: EXCLUDE,
            allowOnly: false,
            update: 'none',
            testTimeout: BASE_TIMEOUT,
            hookTimeout: BASE_TIMEOUT,
            expect: { poll: { timeout: BASE_TIMEOUT / 2 } },
            restoreMocks: true,
            restoreRandom: true,
            unstubEnvs: true,
            unstubGlobals: true,
            chaiConfig: { includeStack: true, truncateThreshold: 0 },
            attachmentsDir: join(artifacts, suite.name, 'attachments'),
            fsModuleCachePath: join(cache, 'vitest', suite.name),
            silent: 'passed-only',
            injectCjsGlobals: false,
            experimental: { traceTimeline: true },
            ...(projects.length > 0 ? { projects } : { include: [] }),
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const linkedFiles: Plugin = {
    name: 'linked-files',
    configureServer({ config }) {
        const { fs } = config.server;
        fs.allow = [...new Set([...fs.allow, ...fs.allow.filter(existsSync).map((path) => normalizePath(realpathSync(path)))])];
    },
};

process.env['RYUK_CONTAINER_IMAGE'] ??= manifest.nx.metadata.docker.images.ryuk;

// --- [EXPORTS] -------------------------------------------------------------------------

export { vitestConfig };
