import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { basename, dirname, join, posix } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import type { PlaywrightTestConfig } from '@playwright/test';
import plugin from '@rasm/nx-playwright';
import { clean } from '@rasm/nx/executors/clean/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Order, Predicate, Record, Struct } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/playwright-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTPUT = { outputPath: '.artifacts/playwright/{projectName}' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const drawing = (name: string) =>
    `const { mkdirSync, writeFileSync } = require('node:fs');\nconst { dirname } = require('node:path');\nconst { test } = require('@playwright/test');\n\ntest('draws', ({}, info) => {\n    const at = info.outputPath('${name}.png');\n    mkdirSync(dirname(at), { recursive: true });\n    writeFileSync(at, '${name}');\n});\n`;
const suiteOutput = (directory: string) => posix.relative('apps/e2e', posix.join(OUTPUT.outputPath.replace('{projectName}', 'e2e'), directory));
const suites = (outputDir = suiteOutput('media'), config: PlaywrightTestConfig = {}) => ({
    'apps/e2e/package.json': '{ "name": "e2e" }',
    'apps/e2e/home.spec.js': drawing('home'),
    'apps/e2e/store.media.js': drawing('tile'),
    'apps/e2e/playwright.config.js': `module.exports = ${Formatter.formatJson({ reporter: [['list']], projects: [{ name: 'suite' }, { name: 'media', testMatch: '**/*.media.js', outputDir }], ...config })};\n`,
});
const run = (workspace: Workspace, task: Parameters<Workspace['context']>[0]) => workspace.execute(runCommands, task);
const servers = (rows: Record.ReadonlyRecord<string, string>) => Record.fromEntries(Record.collect(rows, (name, server) => [[`apps/${name}/project.json`, Formatter.formatJson({ name })] as const, [`apps/${name}/playwright.config.js`, `module.exports = { webServer: ${server} };\n`] as const]).flat());
const waits = ({ nodes }: ProjectGraph) =>
    Record.map(
        Record.filter(nodes, ({ data }) => 'test' in (data.targets ?? {})),
        ({ data }) => (data.targets?.['test']?.dependsOn ?? []).flatMap((on) => (Predicate.isString(on) ? [] : Array.ensure(on.projects ?? []).map((project) => `${project}:${on.target}:${on.waitFor ?? 'started'}`))).toSorted(Order.String),
    );
const pngs = (files: Iterable<string>) => [...files].filter((file) => file.endsWith('.png'));

// --- [COMPOSITION] ---------------------------------------------------------------------

test('runs test after the build of each project the suite depends on, and after no storybook build', async ({ workspace }) => {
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

test.for([
    { declared: 'test.only', outcome: 'fails over a focused test', settled: { status: 'rejected', reason: { errors: [{ reason: { _tag: 'Exited', code: 1 } }] } } },
    { declared: 'test', outcome: 'passes over the same test unfocused', settled: { status: 'fulfilled', value: { success: true } } },
])('$outcome where the config states forbidOnly false', async ({ declared, settled }, { workspace }) => {
    const graph = await workspace.write({ 'apps/e2e/package.json': '{ "name": "e2e" }', 'apps/e2e/playwright.config.js': "module.exports = { forbidOnly: false, reporter: [['list']] };\n", 'apps/e2e/focused.spec.js': `const { test } = require('@playwright/test');\n\n${declared}('passes', () => {});\n` }).graph(plugin);

    const [result] = await Promise.allSettled([run(workspace, { graph, project: 'e2e', target: 'test' })]);

    expect(result).toMatchObject(settled);
});

test.for([
    { place: 'a Vitest config beside it', files: { 'apps/e2e/package.json': '{ "name": "e2e" }', 'apps/e2e/vitest.config.ts': 'export default {};\n' }, tests: ['test', 'test--playwright'] },
    { place: 'a Vitest dependency and no Vitest config', files: { 'apps/e2e/package.json': '{ "name": "e2e", "devDependencies": { "vitest": "*" } }' }, tests: ['test'] },
    { place: 'a Vitest dependency and a root Vitest config', files: { 'apps/e2e/package.json': '{ "name": "e2e", "devDependencies": { "vitest": "*" } }', 'vitest.config.ts': 'export default {};\n' }, tests: ['test', 'test--playwright'] },
    { place: 'a root Vitest config and no Vitest dependency', files: { 'apps/e2e/package.json': '{ "name": "e2e" }', 'vitest.config.ts': 'export default {};\n' }, tests: ['test'] },
])('splits Playwright into its own test target beside $place: $tests', async ({ files, tests }, { workspace }) => {
    const graph = await workspace.write({ ...files, 'apps/e2e/playwright.config.ts': 'export default {};\n' }).graph(plugin);

    expect(
        Record.keys(graph.nodes['e2e']?.data.targets ?? {})
            .filter((name) => name.startsWith('test'))
            .toSorted(),
    ).toStrictEqual(tests);
});

test('waits until ready for the Nx task each reused webServer row runs, however a package manager spells it, and leaves Playwright the rows it launches', async ({ workspace }) => {
    const graph = await workspace
        .write(
            servers({
                npx: "{ command: 'npx nx run app1:serve', reuseExistingServer: true }",
                bare: "{ command: 'nx run api:dev', reuseExistingServer: true }",
                pnpm: "{ command: 'pnpm exec nx run app1:serve', reuseExistingServer: true }",
                bunx: "{ command: 'bunx nx serve app1', reuseExistingServer: true }",
                bun: "{ command: 'bun x nx serve app1', reuseExistingServer: true }",
                yarn: "{ command: 'yarn nx dev api', reuseExistingServer: true }",
                emptyEnv: "{ command: 'nx run app1:serve', reuseExistingServer: true, env: {} }",
                emptyWait: "{ command: 'nx run app1:serve', reuseExistingServer: true, wait: {} }",
                listed: "[{ command: 'nx run app1:serve', reuseExistingServer: true }, { command: 'nx run api1:serve', reuseExistingServer: true }, { command: 'nx run api2:dev', reuseExistingServer: true }, { command: 'nx run app1:serve', reuseExistingServer: true }, { command: 'nx run api3:serve', reuseExistingServer: false }]",
                launched: "{ command: 'nx run app1:serve', reuseExistingServer: false }",
                unstated: "{ command: 'nx run app1:serve' }",
                stdout: "{ command: 'nx run app1:serve', reuseExistingServer: true, wait: { stdout: /ready/ } }",
                stderr: "{ command: 'nx run app1:serve', reuseExistingServer: true, wait: { stderr: /ready/ } }",
                env: "{ command: 'nx run app1:serve', reuseExistingServer: true, env: { PORT: '4300' } }",
                commandless: "{ url: 'http://localhost:4300', reuseExistingServer: true }",
                foreign: "{ command: 'npm run start', reuseExistingServer: true }",
            }),
        )
        .graph(plugin);

    expect(waits(graph)).toStrictEqual({
        npx: ['app1:serve:ready'],
        bare: ['api:dev:ready'],
        pnpm: ['app1:serve:ready'],
        bunx: ['app1:serve:ready'],
        bun: ['app1:serve:ready'],
        yarn: ['api:dev:ready'],
        emptyEnv: ['app1:serve:ready'],
        emptyWait: ['app1:serve:ready'],
        listed: ['api1:serve:ready', 'api2:dev:ready', 'app1:serve:ready'],
        launched: [],
        unstated: [],
        stdout: [],
        stderr: [],
        env: [],
        commandless: [],
        foreign: [],
    });
});

test('warns, naming the command and config, about a reused row whose nx command names no task or a configuration dependsOn cannot state', async ({ workspace }) => {
    const warn = vi.spyOn(console, 'warn').mockReturnValue(undefined);
    const graph = await workspace
        .write(
            servers({
                flagged: "{ command: 'npx nx run app1:serve --port=4200', reuseExistingServer: true }",
                versioned: "{ command: 'npx nx@latest serve app1', reuseExistingServer: true }",
                configured: "{ command: 'npx nx run app1:serve:production', reuseExistingServer: true }",
                foreign: "{ command: 'npm run start', reuseExistingServer: true }",
            }),
        )
        .graph(plugin);
    const warned = warn.mock.calls.flat().toSorted(Order.String);

    expect([waits(graph), warned.map((line) => /^(?<file>\S+): webServer command "(?<command>[^"]+)"/v.exec(String(line))?.slice(1))]).toStrictEqual([
        { flagged: [], versioned: [], configured: [], foreign: [] },
        [
            ['apps/configured/playwright.config.js', 'npx nx run app1:serve:production'],
            ['apps/flagged/playwright.config.js', 'npx nx run app1:serve --port=4200'],
            ['apps/versioned/playwright.config.js', 'npx nx@latest serve app1'],
        ],
    ]);
});

test('keeps pack waiting on the reused server after test, as Nx stops a continuous task no remaining task names', async ({ workspace }) => {
    const graph = await workspace.write(suites(undefined, { webServer: { command: 'nx run app1:serve', reuseExistingServer: true } })).graph(plugin, OUTPUT);

    expect(graph.nodes['e2e']?.data.targets?.['pack']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([{ projects: ['app1'], target: 'serve', waitFor: 'ready' }]);
});

test.for([
    {
        place: 'in the folders the config states, one outside the project',
        options: {},
        files: suites('media', {
            reporter: [
                ['html', { open: 'never', outputFolder: 'reports/html' }],
                ['blob', { outputDir: '../../reports/blob' }],
                ['junit', { outputFile: 'reports/junit.xml' }],
            ],
        }),
        writes: 'junit.xml',
    },
    { place: 'in the default folders of the html and blob reporters', options: {}, files: suites('media', { reporter: [['html', { open: 'never' }], ['blob']] }), writes: 'index.html' },
    { place: 'under outputPath, whatever folders the config states', options: OUTPUT, files: suites('media', { reporter: [['html', { open: 'never', outputFolder: 'reports/html' }], ['blob']] }), writes: 'index.html' },
    { place: 'under outputPath and in the file a reporter states', options: OUTPUT, files: suites('media', { reporter: [['junit', { outputFile: 'reports/junit.xml' }]] }), writes: 'junit.xml' },
    { place: 'in the default file of the perfetto reporter', options: {}, files: suites('media', { reporter: [['perfetto']] }), writes: 'perfetto.json' },
    { place: 'under outputPath for the perfetto reporter', options: OUTPUT, files: suites('media', { reporter: [['perfetto']] }), writes: 'perfetto.json' },
])('caches every file a passing test run writes $place', async ({ options, files, writes }, { workspace }) => {
    const graph = await workspace.write(files).graph(plugin, options);
    const task = { graph, project: 'e2e', target: 'test' };
    const before = workspace.files('node_modules', 'tmp');

    await expect(run(workspace, task)).resolves.toMatchObject({ success: true });

    const written = workspace.files('node_modules', 'tmp').difference(before);

    expect([[...written].some((file) => basename(file) === writes), [...written.difference(workspace.cached(task))]]).toStrictEqual([true, []]);
});

test('routes no folder under outputPath to the json and junit reporters, which print to stdout when no file name reaches them', async ({ workspace }) => {
    const graph = await workspace.write(suites('media', { reporter: [['html', { open: 'never' }], ['json'], ['junit']] })).graph(plugin, OUTPUT);

    expect(graph.nodes['e2e']?.data.targets?.['test']).toMatchObject({
        options: { env: { PLAYWRIGHT_OUTPUT_DIR: '../../.artifacts/playwright/e2e', PLAYWRIGHT_HTML_OUTPUT_DIR: '../../.artifacts/playwright/e2e/html' } },
        outputs: ['{workspaceRoot}/.artifacts/playwright/e2e/test-results', '{workspaceRoot}/.artifacts/playwright/e2e/html'],
    });
});

test('keeps the transform cache a passing run wrote under a plain clean and empties it under clean -c cache', async ({ workspace, scratch }) => {
    const cache = scratch('playwright-transform-');
    vi.stubEnv('PLAYWRIGHT_TRANSFORM_CACHE_DIR', cache);
    vi.stubEnv('PATH', workspace.environment().PATH);
    const graph = await workspace.write({ ...suites('media'), 'apps/e2e/typed.spec.ts': "import { test } from '@playwright/test';\n\ntest('typed', () => {});\n" }).graph(plugin);
    const cached = () => (existsSync(cache) ? readdirSync(cache, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile()).length : 0);
    workspace.committed();
    await run(workspace, { graph, project: 'e2e', target: 'test' });
    const written = cached();
    await workspace.execute(clean, { graph, project: 'e2e', target: 'clean' });
    const kept = cached();
    await workspace.execute(clean, { graph, project: 'e2e', target: 'clean', configuration: 'cache' });

    expect([written > 0, kept === written, cached()]).toStrictEqual([true, true, 0]);
});

test('packs the images of the projects whose outputDir sits under outputPath alone, which test neither runs nor caches', async ({ workspace }) => {
    const graph = await workspace.write(suites()).graph(plugin, OUTPUT);

    await expect(run(workspace, { graph, project: 'e2e', target: 'test' })).resolves.toMatchObject({ success: true });

    const tested = workspace.files('node_modules', 'tmp');

    await expect(run(workspace, { graph, project: 'e2e', target: 'pack' })).resolves.toMatchObject({ success: true });

    const packed = pngs(workspace.files('node_modules', 'tmp').difference(tested));

    const images = (files: readonly string[]) => files.map((file) => [dirname(dirname(file)), basename(file), readFileSync(join(workspace.root, file), 'utf-8')]);

    expect([images(pngs(tested)), images(packed), pngs(workspace.cached({ graph, project: 'e2e', target: 'pack' })), pngs(workspace.cached({ graph, project: 'e2e', target: 'test' })).filter((file) => file.endsWith('tile.png'))]).toStrictEqual([
        [['.artifacts/playwright/e2e/test-results', 'home.png', 'home']],
        [['.artifacts/playwright/e2e/media', 'tile.png', 'tile']],
        packed,
        [],
    ]);
});

test('caches for pack every file its run writes apart from test, leaving the files test wrote as they were', async ({ workspace }) => {
    const graph = await workspace.write(suites(undefined, { reporter: [['html', { open: 'never' }]] })).graph(plugin, OUTPUT);
    await run(workspace, { graph, project: 'e2e', target: 'test' });
    const tested = workspace.cached({ graph, project: 'e2e', target: 'test' });
    const texts = new Map([...tested].map((file) => [file, readFileSync(join(workspace.root, file), 'utf-8')]));
    const before = workspace.files('node_modules', 'tmp');

    await expect(run(workspace, { graph, project: 'e2e', target: 'pack' })).resolves.toMatchObject({ success: true });

    const packed = workspace.cached({ graph, project: 'e2e', target: 'pack' });

    expect([tested.size > 0, packed.size > 0, [...packed.intersection(tested)], [...workspace.files('node_modules', 'tmp').difference(before).difference(packed)], [...texts].filter(([file, text]) => !existsSync(join(workspace.root, file)) || readFileSync(join(workspace.root, file), 'utf-8') !== text)]).toStrictEqual([
        true,
        true,
        [],
        [],
        [],
    ]);
});

test.for([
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

test('tests a project inheriting the config outputDir test routes its results to, and never packs it', async ({ workspace }) => {
    const graph = await workspace.write(suites(undefined, { outputDir: suiteOutput('test-results') })).graph(plugin, OUTPUT);
    const tested: unknown = expect.arrayContaining(['--project=suite']);
    const packed: unknown = expect.not.arrayContaining(['--project=suite']);

    expect(graph.nodes['e2e']?.data.targets).toMatchObject({ test: { options: { commands: [tested] } }, pack: { options: { commands: [packed] } } });
});

test.for([
    { layout: 'no file matches the testMatch of the project under outputPath', files: Struct.omit(suites(), ['apps/e2e/store.media.js']), tile: [] },
    { layout: 'every outputDir sits outside outputPath', files: suites('media'), tile: ['.artifacts/playwright/e2e/test-results'] },
])('runs every project under test alone where $layout', async ({ files, tile }, { workspace }) => {
    const graph = await workspace.write(files).graph(plugin, OUTPUT);

    await expect(run(workspace, { graph, project: 'e2e', target: 'test' })).resolves.toMatchObject({ success: true });
    expect([
        Record.keys(graph.nodes['e2e']?.data.targets ?? {}).filter((name) => /^(?:pack|test)$/v.test(name)),
        pngs(workspace.files('node_modules', 'tmp'))
            .filter((file) => file.endsWith('tile.png'))
            .map((file) => file.split('/').slice(0, 4).join('/')),
    ]).toStrictEqual([['test'], tile]);
});

test('packs alone, with no test target, where every project writes under outputPath', async ({ workspace }) => {
    const graph = await workspace.write(Struct.omit(suites(undefined, { projects: [{ name: 'media', testMatch: '**/*.media.js', outputDir: suiteOutput('media') }] }), ['apps/e2e/home.spec.js'])).graph(plugin, OUTPUT);

    await expect(run(workspace, { graph, project: 'e2e', target: 'pack' })).resolves.toMatchObject({ success: true });
    expect([Record.keys(graph.nodes['e2e']?.data.targets ?? {}).filter((name) => /^(?:pack|test)$/v.test(name)), pngs(workspace.files('node_modules', 'tmp')).map((file) => file.split('/').slice(0, 4).join('/'))]).toStrictEqual([['pack'], ['.artifacts/playwright/e2e/media']]);
});
