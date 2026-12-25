import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { startApp } from '@rasm/testing/web/start-app';
import { startWorker } from '@rasm/testing/web/start-worker';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { hostedApp } from '@rasm/web-hosting/vite/hosted-app.node';
import { Context, DateTime, Effect, FileSystem, Formatter, Layer, Queue, Record, Schedule, Schema, Stream, String, Struct } from 'effect';
import { HttpClient, type HttpClientResponse } from 'effect/http';
import { CorePaths } from 'miniflare';
import { createBuilder, createServer, type InlineConfig, type Plugin } from 'vite';
import { vi } from 'vitest';
import { hosting } from '#/drawing/hosting';

// --- [VALUES] --------------------------------------------------------------------------

const root = join(import.meta.dirname, 'drawing');
const PLAN = 'A+B: plan #1*.txt';
const COUNTING_SERVER = `
import { DurableObject } from 'cloudflare:workers';
import served from ${Formatter.formatJson(join(root, 'server/main.ts'))};
export class SheetCounter extends DurableObject {
    async add() {
        const count = ((await this.ctx.storage.get('count')) ?? 0) + 1;
        await this.ctx.storage.put('count', count);
        return count;
    }
}
export default { ...served, fetch: async (request, env, context) => (request.method === 'POST' ? new Response(await context.exports.SheetCounter.getByName('all').add()) : served.fetch(request, env, context)) };
`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const build = (config: InlineConfig, { server, ...options }: Parameters<typeof hostedApp>[1]) => Effect.promise(() => createBuilder({ configFile: false, logLevel: 'warn', ...config, plugins: [hostedApp(hosting, { server: resolve(root, server), ...options })] }).then((builder) => builder.buildApp()));

const template = (title: string) => `<!DOCTYPE html><html lang="en"><head><title>${title}</title></head><body><div id="app"><!--app-html--></div></body></html>`;
const decodeAddress = Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Port }));
const read = Effect.flatMap(({ text }: HttpClientResponse.HttpClientResponse) => text);

// --- [FIXTURES] ------------------------------------------------------------------------

const folder = FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());

class Bundle extends Context.Service<Bundle, string>()('@rasm/test-web-hosting/serve.test/Bundle') {
    static readonly layer = Layer.effect(
        Bundle,
        Effect.gen(function* () {
            vi.stubEnv('NODE_ENV', 'production');
            const [outDir, publicDir] = yield* Effect.all([folder, folder]);
            const files = yield* FileSystem.FileSystem;
            yield* files.makeDirectory(join(publicDir, 'plans'));
            yield* Effect.forEach(Record.toEntries({ [PLAN]: 'Plan of the first floor', 'plans/index.html': template('Plans'), 'sheet.html': template('Sheet') }), ([name, text]) => files.writeFileString(join(publicDir, name), text), { discard: true });
            yield* build({ root, publicDir, build: { outDir, emptyOutDir: true } }, { server: 'server/main.ts', worker: { compatibilityDate: '2026-11-27', env: { TOKEN: { type: 'secrets-store-secret', storeId: 'account', secretName: 'token' } } } });
            return join(outDir, App.bundle.environment, `${App.bundle.entry}.js`);
        }),
    );
}

const forwarded = { _tag: 'ForwardAuth', id: 'x-forwarded-user', email: 'x-forwarded-email', logout: '/' } as const;
const hosts = {
    Node: (state: string, identity: Readonly<Record<string, string>>) => Bundle.use((entry) => startApp({ entry, env: { LOG_LEVEL: 'warning', NOTES: join(state, 'notes.sqlite'), EXPORTS: join(state, 'exports.sqlite'), ...identity } })),
    workerd: (state: string, identity: Readonly<Record<string, string>>) => startWorker({ root, state, env: { LOG_LEVEL: 'warning', ...identity } }),
};
const start = Effect.fnUntraced(function* (host: keyof typeof hosts, state: string) {
    const identity = yield* Identity.encodeEnv(forwarded);
    const { client } = yield* hosts[host](state, identity);
    return client;
});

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
        'renders into the template a page names, and refuses one its assets lack at each request, on %s',
        Effect.fnUntraced(function* (host) {
            const [state, identity] = yield* Effect.all([folder, Identity.encodeEnv(forwarded)]);
            const { client, written } = yield* hosts[host](state, identity);
            const answers = yield* Effect.forEach(['/plans/', '/sheet.html', '/missing.html', '/missing.html', '/../index.js'], (name) =>
                Effect.flatMap(client.get('/print', { urlParams: { template: name } }), ({ status, text }) => Effect.map(text, (html) => [status, /<title[^>]*>(?<title>[^<]*)/v.exec(html)?.groups?.['title']])),
            );
            assert.deepStrictEqual(answers, [
                [200, 'Plans'],
                [200, 'Sheet'],
                [503, undefined],
                [503, undefined],
                [503, undefined],
            ]);
            const refusals = yield* Stream.fromIterableEffectRepeat(written).pipe(
                Stream.map((line) => /"body":"(?<body>[^"]*)"/v.exec(line)?.groups?.['body']),
                Stream.take(3),
                Stream.runCollect,
            );
            assert.deepStrictEqual(refusals, ['/missing.html: unavailable', '/missing.html: unavailable', '/../index.js: unavailable']);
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
                Effect.tap((client) => Effect.andThen(client.post('/notes'), read(client.get('/notes')).pipe(Effect.repeat({ until: String.isNonEmpty, schedule: Schedule.spaced('20 millis') })))),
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

    methods.effect.each(['Node', 'workerd'] as const)(
        'names who a proxy signed in, from the access the app declares, on %s',
        Effect.fnUntraced(function* (host) {
            const client = yield* Effect.flatMap(folder, (state) => start(host, state));
            const sessions = yield* Effect.forEach([{}, { 'x-forwarded-user': 'guest', 'x-forwarded-email': 'guest@example.com' }, { 'x-forwarded-user': 'owner', 'x-forwarded-email': 'owner@example.com' }], (headers) => read(client.get('/session', { headers })));
            assert.deepStrictEqual(sessions, ['signedOut', 'signedIn', 'allowed']);
        }),
    );

    methods.effect.each(['Node', 'workerd'] as const)(
        'tells a caller past its limit when to come back on %s',
        Effect.fnUntraced(function* (host) {
            const client = yield* Effect.flatMap(folder, (state) => start(host, state));
            const [first, second] = yield* Effect.all([client.get('/downloads'), client.get('/downloads')]);
            const wait = Number(second.headers['retry-after']);
            assert.deepStrictEqual({ statuses: [first.status, second.status], isWithinWindow: wait > 0 && wait <= 60 }, { statuses: [200, 429], isWithinWindow: true });
        }),
    );

    methods.effect(
        'runs a schedule Cloudflare fires on Mondays under its own number for that day',
        Effect.fnUntraced(function* () {
            const client = yield* Effect.flatMap(folder, (state) => start('workerd', state));
            yield* client.get(CorePaths.SCHEDULED, { urlParams: { cron: '0 3 * * 2' } });
            assert.strictEqual(yield* read(client.get('/notes')), 'Archived elevation');
        }),
    );

    methods.effect.each(['Node', 'workerd'] as const)(
        'serves a file under each address its name has, beside its security headers, on %s',
        Effect.fnUntraced(function* (host) {
            const client = HttpClient.followRedirects(yield* Effect.flatMap(folder, (state) => start(host, state)));
            const answers = yield* Effect.forEach([encodeURIComponent(PLAN), encodeURI(PLAN).replace('#', '%23')], (path) => Effect.flatMap(client.get(`/${path}`), ({ status, headers, text }) => Effect.map(text, (plan) => ({ status, plan, sniffed: headers['x-content-type-options'] }))));
            const answer = { status: 200, plan: 'Plan of the first floor', sniffed: 'nosniff' };
            assert.deepStrictEqual(answers, [answer, answer]);
        }),
    );

    methods.effect(
        'keeps a count in a Durable Object the server file exports, in a Worker dated before Cloudflare gave each one the modules of Node',
        Effect.fnUntraced(function* () {
            const [dated, state, files] = yield* Effect.all([folder, folder, FileSystem.FileSystem]);
            yield* files.copyFile(join(root, 'index.html'), join(dated, 'index.html'));
            yield* files.symlink(join(import.meta.dirname, 'node_modules'), join(dated, 'node_modules'));
            yield* files.writeFileString(join(dated, 'server.js'), COUNTING_SERVER);
            yield* build({ root: dated }, { server: join(dated, 'server.js'), node: false, worker: { compatibilityDate: '2026-08-03', exports: { SheetCounter: { type: 'durable-object', storage: 'sqlite' } } } });
            const { client } = yield* startWorker({ root: dated, state, env: { LOG_LEVEL: 'warning', ...(yield* Identity.encodeEnv(forwarded)) } });
            assert.strictEqual((yield* client.get(App.probes.liveness)).status, 204);
            assert.deepStrictEqual(yield* Effect.all([read(client.post('/sheets')), read(client.post('/sheets'))]), ['1', '2']);
        }),
    );

    methods.effect(
        'names the shared secret that has no value on workerd, in place of calling it missing',
        Effect.fnUntraced(function* () {
            const client = yield* Effect.flatMap(folder, (state) => start('workerd', state));
            assert.include(yield* read(client.get('/token')), 'Failed to read Secrets Store binding TOKEN');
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
        'answers a secured page and its sign-in form, before and after an edit of a server file',
        Effect.fnUntraced(function* () {
            const state = yield* folder;
            const listening = yield* Queue.unbounded<unknown>();
            const reportAddress: Plugin = {
                name: 'report-address',
                configureServer: ({ httpServer }) => {
                    httpServer?.once('listening', () => {
                        Queue.offerUnsafe(listening, httpServer.address());
                    });
                },
            };
            yield* Effect.acquireRelease(
                Effect.promise(() =>
                    createServer({
                        root,
                        configFile: false,
                        logLevel: 'warn',
                        cacheDir: join(state, 'cache'),
                        server: { host: '127.0.0.1', port: 0 },
                        plugins: [reportAddress, hostedApp(hosting, { server: './server/main.ts', worker: { compatibilityDate: '2026-11-27', vite: { persistState: { path: join(state, 'storage') }, inspectorPort: false, remoteBindings: false } } })],
                    }).then((created) => created.listen()),
                ),
                (held) => Effect.promise(() => held.close()),
            );
            const answers = Queue.take(listening).pipe(
                Effect.flatMap(decodeAddress),
                Effect.flatMap(({ port }) => Effect.forEach(['', 'signin'], (path) => Effect.flatMap(HttpClient.get(`http://127.0.0.1:${port}/${path}`), ({ status, text }) => Effect.map(text, (html) => [status, /<h1>Drawings<\/h1>|<form method="post">/v.exec(html)?.[0]])))),
            );
            const expected = [
                [200, '<h1>Drawings</h1>'],
                [200, '<form method="post">'],
            ];
            assert.deepStrictEqual(yield* answers, expected);
            yield* FileSystem.FileSystem.use((files) => Effect.flatMap(DateTime.now, (now) => files.utimes(fileURLToPath(import.meta.resolve('#/drawing/server/main')), DateTime.toDateUtc(now), DateTime.toDateUtc(now))));
            assert.deepStrictEqual(yield* answers, expected);
        }),
    );
});
