import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { basename, dirname, join, posix } from 'node:path';
import type { PlaywrightTestConfig } from '@playwright/test';
import plugin from '@rasm/nx-playwright';
import { cleanExecutor } from '@rasm/nx/executors/clean/executor';
import { runExecutor } from '@rasm/nx/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Order, Predicate, Record, Struct } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/playwright-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const contents = (workspace: Workspace, files: Iterable<string>) => [...files].toSorted(Order.String).map((file) => [file, readFileSync(join(workspace.root, file), 'utf-8')] as const);
const pngs = (files: Iterable<string>) => [...files].filter((file) => file.endsWith('.png'));
const run = (workspace: Workspace, task: Parameters<Workspace['context']>[0]) => workspace.execute(runExecutor, task);

// --- [FIXTURES] ------------------------------------------------------------------------

const OUTPUT = { outputPath: '.artifacts/playwright/{projectName}' };

const drawing = (name: string) =>
    `const { mkdirSync, writeFileSync } = require('node:fs');\nconst { dirname } = require('node:path');\nconst { test } = require('@playwright/test');\n\ntest('draws', ({}, info) => {\n    const at = info.outputPath('${name}.png');\n    mkdirSync(dirname(at), { recursive: true });\n    writeFileSync(at, '${name}');\n});\n`;

const suiteOutput = (directory: string) => posix.relative('apps/e2e', posix.join(OUTPUT.outputPath.replace('{projectName}', 'e2e'), directory));

const suites = (outputDir = suiteOutput('media'), config: PlaywrightTestConfig = {}) => ({
    'apps/e2e/package.json': '{ "name": "e2e" }',
    'apps/e2e/home.spec.js': drawing('home'),
    'apps/e2e/store.media.js': drawing('tile'),
    'apps/e2e/playwright.config.js': `module.exports = ${Formatter.formatJson({ reporter: [['list']], projects: [{ name: 'suite' }, { name: 'media', testMatch: '**/*.media.js', outputDir }], ...config })};\n`,
});

// --- [TESTS] ---------------------------------------------------------------------------

test.concurrent('runs test after the build of each project the suite depends on, and after no storybook build', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'apps/e2e/package.json': '{ "name": "e2e", "nx": { "implicitDependencies": ["extension", "lib"] } }',
            'apps/e2e/playwright.config.js': 'module.exports = {};\n',
            'apps/extension/project.json': '{ "name": "extension", "targets": { "build": { "executor": "nx:noop" }, "build-storybook": { "executor": "nx:noop" } } }',
            'apps/lib/project.json': '{ "name": "lib", "targets": { "build": { "executor": "nx:noop" } } }',
            'apps/site/project.json': '{ "name": "site", "targets": { "build": { "executor": "nx:noop" } } }',
        })
        .graph(plugin);

    expect(
        workspace
            .context({ graph, project: 'e2e', target: 'test' })
            .taskGraph?.dependencies['e2e:test']?.map(({ id }) => id)
            .toSorted(),
    ).toStrictEqual(['extension:build', 'lib:build']);
});

test.concurrent('fails over a focused test where the config states forbidOnly false', async ({ workspace }) => {
    const graph = await workspace.write({ ...suites('media', { forbidOnly: false }), 'apps/e2e/focused.spec.js': "const { test } = require('@playwright/test');\n\ntest.only('focused', () => {});\n" }).graph(plugin);

    await expect(run(workspace, { graph, project: 'e2e', target: 'test' })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 1 } }] });
    expect(workspace.printed).toContain("item focused with '.only' is not allowed");
});

test('waits until ready for the Nx task each reused webServer row runs, however a package manager spells it, leaves Playwright the rows it launches, and names each reused row whose nx command states no task dependsOn can name', async ({ workspace }) => {
    const warn = vi.spyOn(console, 'warn').mockReturnValue(undefined);
    const webServer = [
        "{ command: 'npx nx run npx:serve', reuseExistingServer: true }",
        "{ command: 'nx run bare:dev', reuseExistingServer: true }",
        "{ command: 'pnpm exec nx run pnpm:serve', reuseExistingServer: true }",
        "{ command: 'bunx nx serve bunx', reuseExistingServer: true }",
        "{ command: 'bun x nx serve bun', reuseExistingServer: true }",
        "{ command: 'yarn nx dev yarn', reuseExistingServer: true }",
        "{ command: 'nx run no-env:serve', reuseExistingServer: true, env: {} }",
        "{ command: 'nx run no-wait:serve', reuseExistingServer: true, wait: {} }",
        "{ command: 'nx run twice:serve', reuseExistingServer: true }",
        "{ command: 'nx run twice:serve', reuseExistingServer: true }",
        `{ command: "pnpm exec nx run 'quoted:serve'", cwd: '../..', reuseExistingServer: true }`,
        "{ command: 'nx serve outside', cwd: '../../..', reuseExistingServer: true }",
        "{ command: 'nx run launched:serve', reuseExistingServer: false }",
        "{ command: 'nx run unstated:serve' }",
        "{ command: 'nx run stdout:serve', reuseExistingServer: true, wait: { stdout: /ready/ } }",
        "{ command: 'nx run stderr:serve', reuseExistingServer: true, wait: { stderr: /ready/ } }",
        "{ command: 'nx run env:serve', reuseExistingServer: true, env: { PORT: '4300' } }",
        "{ url: 'http://localhost:4300', reuseExistingServer: true }",
        "{ command: 'npm run start', reuseExistingServer: true }",
        "{ command: 'npx nx run flagged:serve --port=4200', reuseExistingServer: true }",
        "{ command: 'npx nx@latest serve versioned', reuseExistingServer: true }",
        "{ command: 'npx nx run configured:serve:production', reuseExistingServer: true }",
        "{ command: 'nx serve $APP', reuseExistingServer: true }",
        "{ command: 'nx serve app>log', reuseExistingServer: true }",
        "{ command: 'nx serve app && echo ready', reuseExistingServer: true }",
        `{ command: "nx serve '*'", reuseExistingServer: true }`,
        `{ command: "nx run '!app:serve'", reuseExistingServer: true }`,
    ];
    const graph = await workspace.write({ 'apps/e2e/package.json': '{ "name": "e2e" }', 'apps/e2e/playwright.config.js': `module.exports = { webServer: [${webServer.join()}] };\n` }).graph(plugin);

    expect(graph.nodes['e2e']?.data.targets?.['test']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([
        { projects: ['bun', 'bunx', 'no-env', 'no-wait', 'npx', 'pnpm', 'quoted', 'twice'], target: 'serve', waitFor: 'ready' },
        { projects: ['bare', 'yarn'], target: 'dev', waitFor: 'ready' },
    ]);
    expect(warn.mock.calls.flat().map((line) => /^(?<file>\S+): webServer command "(?<command>[^"]+)"/v.exec(String(line))?.slice(1))).toStrictEqual(
        ['npx nx run flagged:serve --port=4200', 'npx nx@latest serve versioned', 'npx nx run configured:serve:production', 'nx serve $APP', 'nx serve app>log', 'nx serve app && echo ready', "nx serve '*'", "nx run '!app:serve'"].map((command) => ['apps/e2e/playwright.config.js', command]),
    );
});

test.concurrent('keeps pack waiting on the reused server after test, as Nx stops a continuous task no remaining task names', async ({ workspace }) => {
    const graph = await workspace.write(suites(undefined, { webServer: { command: 'nx run app1:serve', reuseExistingServer: true } })).graph(plugin, OUTPUT);

    expect(graph.nodes['e2e']?.data.targets?.['pack']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([{ projects: ['app1'], target: 'serve', waitFor: 'ready' }]);
});

test.concurrent('keeps a nondefault project out of the default run even when both projects are unnamed', async ({ workspace }) => {
    const projects = [{}, { default: false, testDir: '../../manual', webServer: { command: 'nx serve manual', reuseExistingServer: true, port: 4300 } }];
    const graph = await workspace.write(suites(undefined, { projects })).graph(plugin);
    const target = graph.nodes['e2e']?.data.targets?.['test'];

    expect(target?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([]);
    expect(target?.inputs).not.toContainEqual({ env: 'HTTPS_PROXY' });
    expect(target?.inputs).not.toContain('{workspaceRoot}/manual/**/*');
});

test.concurrent.for([true, false])('limits a setup server with reuseExistingServer=%s to the pack project that needs it', async (reuseExistingServer, { workspace }) => {
    const projects = [
        { name: 'suite', testMatch: '**/*.spec.js' },
        { name: 'media', testMatch: '**/*.media.js', outputDir: suiteOutput('media'), dependencies: ['setup'] },
        { name: 'setup', testMatch: '**/start.js', webServer: { command: 'nx serve preview', reuseExistingServer, port: 4300 } },
    ];
    const graph = await workspace.write(suites(undefined, { projects })).graph(plugin, OUTPUT);
    const targets = graph.nodes['e2e']?.data.targets;
    const waiting = (name: string) => targets?.[name]?.dependsOn?.filter(Predicate.isObject);

    expect(waiting('test')).toStrictEqual([]);
    expect(waiting('pack')).toStrictEqual(reuseExistingServer ? [{ projects: ['preview'], target: 'serve', waitFor: 'ready' }] : []);
    expect(targets?.['test']?.inputs).not.toContainEqual({ env: 'HTTPS_PROXY' });
    expect(targets?.['pack']?.inputs).toContainEqual({ env: 'HTTPS_PROXY' });
    expect(targets?.['test']?.parallelism).not.toBe(false);
    expect(targets?.['pack']?.parallelism === false).toBe(!reuseExistingServer);
});

test.concurrent.for([
    {
        place: 'in the folders and files the config states, one outside the project',
        options: {},
        reporter: [
            ['html', { open: 'never', outputFolder: 'reports/html' }],
            ['blob', { outputDir: '../../reports/blob' }],
            ['junit', { outputFile: 'reports/junit.xml' }],
        ] as const,
        writes: ['index.html', 'junit.xml'],
    },
    { place: 'in the default folder of each reporter', options: {}, reporter: [['html', { open: 'never' }], ['blob'], ['perfetto']] as const, writes: ['index.html', 'perfetto.json'] },
    {
        place: 'under outputPath, whatever folders the config states, and in the file a reporter states',
        options: OUTPUT,
        reporter: [['html', { open: 'never', outputFolder: 'reports/html' }], ['blob'], ['junit', { outputFile: 'reports/junit.xml' }], ['perfetto']] as const,
        writes: ['index.html', 'junit.xml', 'perfetto.json'],
    },
])('caches every file a passing test run writes $place', async ({ options, reporter, writes }, { workspace }) => {
    const graph = await workspace.write(suites('media', { reporter: [...reporter] })).graph(plugin, options);
    const task = { graph, project: 'e2e', target: 'test' };
    const before = workspace.files('node_modules');

    await expect(run(workspace, task)).resolves.toMatchObject({ success: true });

    const writtenFiles = workspace.files('node_modules').difference(before);

    expect([
        Array.intersection(
            writes,
            [...writtenFiles].map((file) => basename(file)),
        ),
        [...writtenFiles.difference(workspace.cached(task))],
    ]).toStrictEqual([writes, []]);
});

test.concurrent('routes no folder under outputPath to the json and junit reporters, which print to stdout when no file name reaches them', async ({ workspace }) => {
    const graph = await workspace.write(suites('media', { reporter: [['html', { open: 'never' }], ['json'], ['junit']] })).graph(plugin, OUTPUT);

    expect(graph.nodes['e2e']?.data.targets?.['test']).toMatchObject({
        options: { env: { PLAYWRIGHT_OUTPUT_DIR: '../../.artifacts/playwright/e2e', PLAYWRIGHT_HTML_OUTPUT_DIR: '../../.artifacts/playwright/e2e/html' } },
        outputs: ['{workspaceRoot}/.artifacts/playwright/e2e/test-results', '{workspaceRoot}/.artifacts/playwright/e2e/html'],
    });
});

test.concurrent('keeps the transform cache a passing run wrote under a plain clean and empties it under clean -c cache', async ({ workspace, scratch }) => {
    const cache = scratch('playwright-transform-');
    vi.stubEnv('PLAYWRIGHT_TRANSFORM_CACHE_DIR', cache);
    vi.stubEnv('PATH', workspace.environment().PATH);
    const graph = await workspace.write({ ...suites('media'), 'apps/e2e/typed.spec.ts': "import { test } from '@playwright/test';\n\ntest('typed', () => {});\n" }).graph(plugin);
    const cached = () => (existsSync(cache) ? readdirSync(cache, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile()).length : 0);
    workspace.committed();
    await run(workspace, { graph, project: 'e2e', target: 'test' });
    const cachedAfterRun = cached();
    await workspace.execute(cleanExecutor, { graph, project: 'e2e', target: 'clean' });
    const cachedAfterClean = cached();
    await workspace.execute(cleanExecutor, { graph, project: 'e2e', target: 'clean', configuration: 'cache' });

    expect([cachedAfterRun > 0, cachedAfterClean === cachedAfterRun, cached()]).toStrictEqual([true, true, 0]);
});

test.concurrent('packs the images of the projects whose outputDir sits under outputPath alone, which test neither runs nor caches, and leaves the files test wrote as they were', async ({ workspace }) => {
    const graph = await workspace.write(suites(undefined, { reporter: [['html', { open: 'never' }]] })).graph(plugin, OUTPUT);
    const cached = (target: string) => contents(workspace, workspace.cached({ graph, project: 'e2e', target }));
    const images = (files: ReturnType<typeof cached>) => files.filter(([file]) => file.endsWith('.png')).map(([file, text]) => [dirname(dirname(file)), basename(file), text]);
    const before = workspace.files('node_modules');

    await expect(run(workspace, { graph, project: 'e2e', target: 'test' })).resolves.toMatchObject({ success: true });

    const tested = cached('test');

    await expect(run(workspace, { graph, project: 'e2e', target: 'pack' })).resolves.toMatchObject({ success: true });

    const packed = cached('pack');

    expect([images(tested), images(packed)]).toStrictEqual([[['.artifacts/playwright/e2e/test-results', 'home.png', 'home']], [['.artifacts/playwright/e2e/media', 'tile.png', 'tile']]]);
    expect(contents(workspace, workspace.files('node_modules').difference(before))).toStrictEqual([...tested, ...packed].toSorted(Order.mapInput(Order.String, ([file]) => file)));
});

test.concurrent.for([
    { setup: 'used by the pack projects alone', dependencies: [], tested: '' },
    { setup: 'shared with ordinary tests', dependencies: ['setup'], tested: 'setup\nteardown\n' },
])('runs a setup project $setup and its teardown once per run', async ({ dependencies, tested }, { workspace }) => {
    const log = 'tmp/lifecycle.log';
    const relativeLog = posix.relative('apps/e2e', log);
    const support = posix.relative('apps/e2e', '.artifacts/playwright-support');
    const projects = [
        { name: 'suite', dependencies },
        ...['media', 'preview'].map((name) => ({ name, testMatch: '**/*.media.js', outputDir: suiteOutput(name), dependencies: ['setup'] })),
        { name: 'setup', testMatch: '**/start.js', outputDir: posix.join(support, 'setup'), teardown: 'teardown' },
        { name: 'teardown', testMatch: '**/stop.js', outputDir: posix.join(support, 'teardown') },
    ];
    const step = (name: string) => `${drawing(name)}\ntest.afterAll(() => require('node:fs').appendFileSync('${relativeLog}', '${name}\\n'));`;
    const graph = await workspace
        .write({
            ...suites(undefined, { reporter: 'list', projects }),
            [log]: '',
            'apps/e2e/start.js': step('setup'),
            'apps/e2e/stop.js': step('teardown'),
            'apps/e2e/store.media.js': `${drawing('tile')}\ntest.beforeAll(() => require('@playwright/test').expect(require('node:fs').readFileSync('${relativeLog}', 'utf-8')).toBe(${Formatter.formatJson(`${tested}setup\n`)}));`,
        })
        .graph(plugin, OUTPUT);
    const phases = () => readFileSync(join(workspace.root, log), 'utf-8');

    await expect(run(workspace, { graph, project: 'e2e', target: 'test' })).resolves.toMatchObject({ success: true });

    const afterTest = phases();

    await expect(run(workspace, { graph, project: 'e2e', target: 'pack' })).resolves.toMatchObject({ success: true });

    expect([
        afterTest,
        phases(),
        pngs(workspace.cached({ graph, project: 'e2e', target: 'pack' }))
            .map((file) => dirname(dirname(file)))
            .toSorted(),
    ]).toStrictEqual([tested, `${tested}setup\nteardown\n`, ['.artifacts/playwright-support/setup', '.artifacts/playwright-support/teardown', '.artifacts/playwright/e2e/media', '.artifacts/playwright/e2e/preview']]);
});

test.concurrent('tests a project inheriting the config outputDir test routes its results to, and never packs it', async ({ workspace }) => {
    const graph = await workspace.write(suites(undefined, { outputDir: suiteOutput('test-results') })).graph(plugin, OUTPUT);
    const tested: unknown = expect.arrayContaining(['--project=suite']);
    const packed: unknown = expect.not.arrayContaining(['--project=suite']);

    expect(graph.nodes['e2e']?.data.targets).toMatchObject({ test: { options: { commands: [tested] } }, pack: { options: { commands: [packed] } } });
});

test.concurrent.for([
    { layout: 'no file matches the testMatch of the project under outputPath', files: Struct.omit(suites(), ['apps/e2e/store.media.js']), target: 'test', tile: [] },
    { layout: 'every outputDir sits outside outputPath', files: suites('media'), target: 'test', tile: ['.artifacts/playwright/e2e/test-results'] },
    { layout: 'every project writes under outputPath', files: Struct.omit(suites(undefined, { projects: [{ name: 'media', testMatch: '**/*.media.js', outputDir: suiteOutput('media') }] }), ['apps/e2e/home.spec.js']), target: 'pack', tile: ['.artifacts/playwright/e2e/media'] },
])('runs every project under $target alone where $layout', async ({ files, target, tile }, { workspace }) => {
    const graph = await workspace.write(files).graph(plugin, OUTPUT);

    await expect(run(workspace, { graph, project: 'e2e', target })).resolves.toMatchObject({ success: true });
    expect([
        Record.keys(graph.nodes['e2e']?.data.targets ?? {}).filter((name) => /^(?:pack|test)$/v.test(name)),
        pngs(workspace.files('node_modules'))
            .filter((file) => file.endsWith('tile.png'))
            .map((file) => file.split('/').slice(0, 4).join('/')),
    ]).toStrictEqual([[target], tile]);
});
