import { join } from 'node:path';
import { cloudflare } from '@cloudflare/vite-plugin';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { startApp } from '@rasm/testing/web/start-app';
import { startWorker } from '@rasm/testing/web/start-worker';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { App } from '@rasm/web-hosting/app';
import { assetHeaders } from '@rasm/web-hosting/vite/asset-headers.node';
import { nodeServer } from '@rasm/web-hosting/vite/node-server.node';
import { Context, Effect, FileSystem, Layer, Record, Schedule, String, Struct } from 'effect';
import { HttpClient, type HttpClientResponse } from 'effect/http';
import { createBuilder, createServer } from 'vite';
import { vi } from 'vitest';
import { hosting } from '#/drawing/hosting';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.flatMap(({ text }: HttpClientResponse.HttpClientResponse) => text);

// --- [FIXTURES] ------------------------------------------------------------------------

const root = join(import.meta.dirname, 'drawing');

class Bundle extends Context.Service<Bundle, string>()('@rasm/test-web-hosting/serve.test/Bundle') {
    static readonly layer = Layer.effect(
        Bundle,
        Effect.gen(function* () {
            vi.stubEnv('NODE_ENV', 'production');
            const outDir = yield* FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());
            const builder = yield* Effect.promise(() => createBuilder({ root, configFile: false, logLevel: 'warn', build: { outDir }, plugins: [cloudflare({ types: { generate: false } }), assetHeaders(hosting), nodeServer('./server/main.ts')] }));
            yield* Effect.promise(() => builder.buildApp());
            return join(outDir, App.bundle.environment, `${App.bundle.entry}.js`);
        }),
    );
}

const hosts = { Node: (state: string) => Bundle.use((entry) => startApp({ entry, env: { LOG_LEVEL: 'warning', NOTES: join(state, 'notes.sqlite'), EXPORTS: join(state, 'exports.sqlite') } })), workerd: (state: string) => startWorker({ root, state, env: { LOG_LEVEL: 'warning' } }) };
const start = Effect.fnUntraced(function* (host: keyof typeof hosts, state: string) {
    const { client } = yield* hosts[host](state);
    return client;
});
const folder = FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provideMerge(Bundle.layer, [layerNodeHttp, layer]), { excludeTestServices: true, timeout: '1 minute' })('built server', (methods) => {
    methods.effect.each(['Node', 'workerd'] as const)(
        'answers its probes, a secured page of a template without a nonce placeholder, and the script that page names on %s',
        Effect.fnUntraced(function* (host) {
            const client = yield* Effect.flatMap(folder, (state) => start(host, state));
            assert.deepStrictEqual(yield* Effect.forEach(Record.values(App.probes), (path) => Effect.map(client.get(path), Struct.get('status'))), [204, 204]);
            const page = yield* client.get('/');
            const html = yield* page.text;
            const nonce = /'nonce-(?<nonce>[^']+)'/v.exec(page.headers['content-security-policy'] ?? '')?.groups?.['nonce'];
            assert.deepStrictEqual({ status: page.status, heading: html.includes('<h1>Drawings</h1>'), state: html.includes(`id="state" nonce="${nonce}"`) }, { status: 200, heading: true, state: true });
            yield* validateHtml(html);
            const script = yield* Effect.fromNullishOr(/<script [^>]*src="(?<src>[^"]+)"/v.exec(html)?.groups?.['src']).pipe(Effect.flatMap((src) => client.get(src)));
            assert.deepStrictEqual([script.status, script.headers['cache-control']], [200, 'public, max-age=31536000, immutable']);
        }),
    );

    methods.effect.each(['Node', 'workerd'] as const)(
        'routes pages under one policy beside its assets on %s, with 404 for a path no route names',
        Effect.fnUntraced(function* (host) {
            const client = yield* Effect.flatMap(folder, (state) => start(host, state));
            const answers = yield* Effect.forEach(['/sheets/A-101', '/nowhere'], (path) => Effect.flatMap(client.get(path), ({ status, headers, text }) => Effect.map(text, (html) => ({ status, heading: /<h1>[^<]*<\/h1>/v.exec(html)?.[0], secured: headers['content-security-policy']?.includes("default-src 'none'") }))));
            assert.deepStrictEqual(answers, [
                { status: 200, heading: '<h1>Sheet A-101</h1>', secured: true },
                { status: 404, heading: '<h1>Sheet not found</h1>', secured: true },
            ]);
        }),
    );

    methods.effect.each(['Node', 'workerd'] as const)(
        'finishes work a response left behind, and keeps its entry and the result of a finished workflow across a restart on %s',
        Effect.fnUntraced(function* (host) {
            const state = yield* folder;
            const first = yield* start(host, state).pipe(
                Effect.tap((client) => Effect.andThen(client.post('/notes'), read(client.get('/notes')).pipe(Effect.repeat({ until: String.isNonEmpty, schedule: Schedule.spaced('20 millis') }), Effect.timeout('5 seconds')))),
                Effect.flatMap((client) => read(client.post('/exports'))),
                Effect.scoped,
            );
            const again = yield* start(host, state).pipe(
                Effect.flatMap((client) => Effect.all([read(client.get('/notes')), read(client.post('/exports'))])),
                Effect.scoped,
            );
            assert.match(first, /^A-101 [\d\-a-f]{36}$/v);
            assert.deepStrictEqual(again, ['Quay elevation', first]);
        }),
    );

    methods.effect(
        'stops on Node only once work a response left behind is done',
        Effect.fnUntraced(function* () {
            const state = yield* folder;
            yield* start('Node', state).pipe(
                Effect.flatMap((client) => client.post('/notes')),
                Effect.scoped,
            );
            assert.strictEqual(yield* start('Node', state).pipe(Effect.flatMap((client) => read(client.get('/notes')))), 'Quay elevation');
        }),
    );
});

it.layer(Layer.merge(layerNodeHttp, layer), { excludeTestServices: true, timeout: '1 minute' })('development server', (methods) => {
    methods.effect(
        'answers a secured page from the template and modules on disk',
        Effect.fnUntraced(function* () {
            const state = yield* folder;
            const server = yield* Effect.acquireRelease(
                Effect.promise(() =>
                    createServer({ root, configFile: false, logLevel: 'warn', cacheDir: join(state, 'cache'), server: { host: '127.0.0.1', port: 0 }, plugins: [cloudflare({ persistState: { path: join(state, 'storage') }, inspectorPort: false, remoteBindings: false, types: { generate: false } })] }).then((created) =>
                        created.listen(),
                    ),
                ),
                (held) => Effect.promise(() => held.close()),
            );
            const [origin] = yield* Effect.fromNullishOr(server.resolvedUrls?.local);
            const page = yield* HttpClient.get(`${origin}`);
            const html = yield* page.text;
            assert.deepStrictEqual({ status: page.status, heading: html.includes('<h1>Drawings</h1>') }, { status: 200, heading: true }, html);
        }),
    );
});
