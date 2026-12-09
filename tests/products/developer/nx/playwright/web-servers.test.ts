import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Filter, Option, Order, pipe, Predicate, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { installPlaywright } from '#/fixtures';

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

const projects = (servers: Record.ReadonlyRecord<string, string>) =>
    Record.fromEntries(
        Record.collect(servers, (name, server): readonly (readonly [string, string])[] => [
            [`apps/${name}/project.json`, Schema.encodeSync(Json)({ name })],
            [`apps/${name}/playwright.config.js`, `module.exports = { webServer: ${server} };\n`],
        ]).flat(),
    );

const waits = (graph: ProjectGraph) =>
    pipe(
        graph.nodes,
        Record.filterMap(Filter.fromPredicateOption(({ data }) => Option.fromUndefinedOr(data.targets?.['test']))),
        Record.map(({ dependsOn = [] }) => dependsOn.flatMap((on) => (Predicate.isString(on) ? [] : Array.ensure(on.projects ?? []).map((project) => `${project}:${on.target}:${on.waitFor ?? 'started'}`)))),
        Record.map((rows) => rows.toSorted(Order.String)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installPlaywright(workspace);
});

describe('test dependencies on webServer tasks', () => {
    it('waits until ready for the Nx task a reused webServer row runs, in each form a package manager spells it', async ({ workspace }) => {
        const graph = await workspace
            .write(
                projects({
                    npx: "{ command: 'npx nx run app1:serve', reuseExistingServer: true }",
                    bare: "{ command: 'nx run api:dev', reuseExistingServer: true }",
                    pnpm: "{ command: 'pnpm exec nx run app1:serve', reuseExistingServer: true }",
                    bunx: "{ command: 'bunx nx serve app1', reuseExistingServer: true }",
                    bunx2: "{ command: 'bun x nx serve app1', reuseExistingServer: true }",
                    yarn: "{ command: 'yarn nx dev api', reuseExistingServer: true }",
                    emptyEnv: "{ command: 'nx run app1:serve', reuseExistingServer: true, env: {} }",
                    emptyWait: "{ command: 'nx run app1:serve', reuseExistingServer: true, wait: {} }",
                }),
            )
            .graph(plugin);

        expect(waits(graph)).toStrictEqual({
            npx: ['app1:serve:ready'],
            bare: ['api:dev:ready'],
            pnpm: ['app1:serve:ready'],
            bunx: ['app1:serve:ready'],
            bunx2: ['app1:serve:ready'],
            yarn: ['api:dev:ready'],
            emptyEnv: ['app1:serve:ready'],
            emptyWait: ['app1:serve:ready'],
        });
    });

    it('leaves to Playwright each webServer row it launches itself', async ({ workspace }) => {
        const graph = await workspace
            .write(
                projects({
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

        expect(waits(graph)).toStrictEqual({ launched: [], unstated: [], stdout: [], stderr: [], env: [], commandless: [], foreign: [] });
    });

    it('waits for every reused row of a webServer list and for no row Playwright launches', async ({ workspace }) => {
        const graph = await workspace
            .write(
                projects({
                    listed: "[{ command: 'nx run app1:serve', reuseExistingServer: true }, { command: 'nx run api1:serve', reuseExistingServer: true }, { command: 'nx run api2:dev', reuseExistingServer: true }, { command: 'nx run app1:serve', reuseExistingServer: true }, { command: 'nx run api3:serve', reuseExistingServer: false }]",
                }),
            )
            .graph(plugin);

        expect(waits(graph)).toStrictEqual({ listed: ['api1:serve:ready', 'api2:dev:ready', 'app1:serve:ready'] });
    });

    it('keeps pack--playwright waiting on the reused server after test--playwright, as Nx stops a continuous task no remaining task names', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/e2e/project.json': '{"name":"e2e"}',
                'apps/e2e/smoke.spec.js': 'module.exports = {};\n',
                'apps/e2e/store.media.js': 'module.exports = {};\n',
                'apps/e2e/playwright.config.js': "module.exports = { webServer: { command: 'nx run app1:serve', reuseExistingServer: true }, projects: [{ name: 'suite', testIgnore: '**/*.media.js' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media' }] };\n",
            })
            .graph(plugin, { outputPath: '.artifacts/playwright/{projectName}' });

        expect(graph.nodes['e2e']?.data.targets?.['pack']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([{ projects: ['app1'], target: 'serve', waitFor: 'ready' }]);
    });

    it('warns, naming the command and config, about a reused row whose nx command names no task or a configuration dependsOn cannot state', async ({ workspace }) => {
        const warn = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        const graph = await workspace
            .write(
                projects({
                    flagged: "{ command: 'npx nx run app1:serve --port=4200', reuseExistingServer: true }",
                    versioned: "{ command: 'npx nx@latest serve app1', reuseExistingServer: true }",
                    configured: "{ command: 'npx nx run app1:serve:production', reuseExistingServer: true }",
                    foreign: "{ command: 'npm run start', reuseExistingServer: true }",
                }),
            )
            .graph(plugin);

        expect(waits(graph)).toStrictEqual({ flagged: [], versioned: [], configured: [], foreign: [] });
        expect(warn.mock.calls.flat().toSorted(Order.String)).toStrictEqual([
            expect.stringMatching(/^apps\/configured\/playwright\.config\.js: webServer command "npx nx run app1:serve:production"/u),
            expect.stringMatching(/^apps\/flagged\/playwright\.config\.js: webServer command "npx nx run app1:serve --port=4200"/u),
            expect.stringMatching(/^apps\/versioned\/playwright\.config\.js: webServer command "npx nx@latest serve app1"/u),
        ]);
    });
});
