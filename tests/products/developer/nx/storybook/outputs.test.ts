import { symlinkSync } from 'node:fs';
import { join } from 'node:path';
import { getBuiltinModule } from 'node:process';
import { runExecutor } from '@nx/devkit';
import plugin from '@rasm/nx-storybook';
import { outputs, taskGraph } from '@rasm/testing/nx';
import { Effect, Schema } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { describe, expect, vi } from 'vitest';
import { it as installed } from '#/fixtures';

// --- [MODELS] --------------------------------------------------------------------------

const Indexed = Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Struct({ id: Schema.String })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = installed
    .extend('site', { auto: true }, ({ workspace }) => {
        workspace.write({
            'apps/site/package.json': '{"name":"site"}',
            'apps/site/label.stories.tsx': "export default { title: 'Label', component: () => 'label' };\n\nexport const Shown = {};\n",
            'apps/site/.storybook/main.ts':
                "export default { stories: ['../*.stories.tsx'], framework: { name: '@storybook/react-vite', options: {} }, core: { disableTelemetry: true }, viteFinal: (config) => ({ ...config, build: { ...config.build, rolldownOptions: { output: { codeSplitting: { groups: [{ name: 'vendor', test: /node_modules/, maxSize: 500_000 }] } } } } }) };\n",
        });
    })
    .extend('noBuild', () => {
        const processes = getBuiltinModule('node:child_process');
        const built = Array.of<string>();
        vi.spyOn(processes, 'execFileSync').mockImplementation((file: string, args?: readonly string[]) => {
            built.push([file, ...(args ?? [])].join(' '));
            throw new Error('preview-storybook runs a build of its own');
        });
        return built;
    });

describe('build-storybook and preview-storybook', () => {
    it('declares every file storybook build writes in the project', async ({ workspace }) => {
        const graph = await workspace.graph(plugin, {});
        const before = workspace.files('node_modules', 'tmp');

        const { success } = await workspace.run(graph, 'site', 'build-storybook');

        const written = workspace.files('node_modules', 'tmp').difference(before);

        expect({ success, index: written.has('apps/site/storybook-static/index.html'), undeclared: [...written.difference(workspace.cached(graph, 'site', 'build-storybook'))] }).toStrictEqual({ success: true, index: true, undeclared: [] });
    });

    it('declares as an output the folder each spelling of the storybook build output flag names', async ({ workspace }) => {
        const graph = await workspace.graph(plugin);

        expect([outputs(graph, 'site', 'build-storybook', undefined, { 'output-dir': 'kebab' }), outputs(graph, 'site', 'build-storybook', undefined, { o: 'short' })]).toStrictEqual([expect.arrayContaining(['apps/site/kebab']), expect.arrayContaining(['apps/site/short'])]);
    });

    it('declares every file storybook build writes under outputPath and serves them via preview-storybook with no build of its own', async ({ workspace, noBuild: built, onTestFinished }) => {
        const graph = await workspace.graph(plugin, { outputPath: '.artifacts/storybook/{projectName}' });
        const before = workspace.files('node_modules', 'tmp');
        const { success } = await workspace.run(graph, 'site', 'build-storybook');
        const written = workspace.files('node_modules', 'tmp').difference(before);

        const served = await runExecutor({ project: 'site', target: 'preview-storybook' }, { port: 0 }, workspace.context(graph, 'site', 'preview-storybook'));
        onTestFinished(async () => {
            await served.return?.({ success: true });
        });
        const listening = await served.next();

        const { baseUrl } = await Schema.decodeUnknownPromise(Schema.Struct({ baseUrl: Schema.String }))(listening.value);
        const [{ entries }, rootResponse, missingResponse] = await Effect.all([HttpClient.get(new URL('index.json', `${baseUrl}/`)).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Indexed))), HttpClient.get(`${baseUrl}/`), HttpClient.get(`${baseUrl}/missing.txt`)]).pipe(
            Effect.provide(FetchHttpClient.layer),
            Effect.runPromise,
        );

        expect({
            success,
            index: written.has('.artifacts/storybook/site/index.html'),
            undeclared: [...written.difference(workspace.cached(graph, 'site', 'build-storybook'))],
            after: taskGraph(graph, ['site'], ['preview-storybook']).dependencies['site:preview-storybook'],
            built,
            stories: Object.keys(entries),
            rootStatus: rootResponse.status,
            rootType: rootResponse.headers['content-type'],
            missingStatus: missingResponse.status,
        }).toStrictEqual({
            success: true,
            index: true,
            undeclared: [],
            after: [{ id: 'site:build-storybook' }],
            built: [],
            stories: ['label--shown'],
            rootStatus: 200,
            rootType: 'text/html; charset=utf-8',
            missingStatus: 404,
        });
    });

    it('normalizes {workspaceRoot} outputPath without leading ./ and enforces preview server HTTP method, decoding, and symlink containment', async ({ workspace, onTestFinished }) => {
        workspace.write({
            'secret.txt': 'private',
            '.artifacts/storybook/site/index.html': '<h1>ok</h1>',
        });
        symlinkSync(join(workspace.root, 'secret.txt'), join(workspace.root, '.artifacts/storybook/site/escape.txt'));
        const graph = await workspace.graph(plugin, { outputPath: '{workspaceRoot}/.artifacts/storybook/{projectName}' });
        const previewTarget = graph.nodes['site']?.data.targets?.['preview-storybook'];
        const served = await runExecutor({ project: 'site', target: 'preview-storybook' }, { port: 0 }, workspace.context(graph, 'site', 'preview-storybook'));
        onTestFinished(async () => {
            await served.return?.({ success: true });
        });
        const listening = await served.next();
        const { baseUrl } = await Schema.decodeUnknownPromise(Schema.Struct({ baseUrl: Schema.String }))(listening.value);
        const [head, post, malformed, traversal, symlinkEscape] = await Effect.all([
            HttpClient.execute(HttpClientRequest.head(`${baseUrl}/index.html`)),
            HttpClient.execute(HttpClientRequest.post(`${baseUrl}/index.html`)),
            HttpClient.get(`${baseUrl}/%ZZ`),
            HttpClient.get(`${baseUrl}/..%2F..%2F..%2Fsecret.txt`),
            HttpClient.get(`${baseUrl}/escape.txt`),
        ]).pipe(Effect.provide(FetchHttpClient.layer), Effect.runPromise);

        const previewOptions = await Schema.decodeUnknownPromise(Schema.Struct({ staticFilePath: Schema.String }))(previewTarget?.options);

        expect({
            staticFilePath: previewOptions.staticFilePath,
            outputs: graph.nodes['site']?.data.targets?.['build-storybook']?.outputs?.[0],
            headStatus: head.status,
            postStatus: post.status,
            postAllow: post.headers['allow'],
            malformedStatus: malformed.status,
            traversalStatus: traversal.status,
            symlinkStatus: symlinkEscape.status,
        }).toStrictEqual({
            staticFilePath: '.artifacts/storybook/site',
            outputs: '{workspaceRoot}/.artifacts/storybook/site',
            headStatus: 200,
            postStatus: 405,
            postAllow: 'GET, HEAD',
            malformedStatus: 400,
            traversalStatus: 403,
            symlinkStatus: 403,
        });
    });
});
