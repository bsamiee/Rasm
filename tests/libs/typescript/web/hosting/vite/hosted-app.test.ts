import { join } from 'node:path';
import { readBuildOutput } from '@cloudflare/build-output-utils';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { CacheControl } from '@rasm/http/message/cache-control';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { hostedApp } from '@rasm/web-hosting/vite/hosted-app.node';
import { Cause, Duration, Effect, FileSystem, Record, Struct } from 'effect';
import { createBuilder, type InlineConfig } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const build = Effect.fnUntraced(function* (app: App, worker: NonNullable<Parameters<typeof hostedApp>[1]['worker']>, config: InlineConfig = {}, files: Readonly<Record<string, string>> = {}) {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* fs.makeTempDirectoryScoped();
    yield* fs.symlink(join(import.meta.dirname, '../node_modules'), join(root, 'node_modules'));
    yield* Effect.forEach(Object.entries({ 'server.js': 'export default { fetch: () => new Response(null) };', ...files }), ([name, text]) => fs.writeFileString(join(root, name), text), { discard: true });
    const { workers } = yield* Effect.tryPromise({
        try: () =>
            createBuilder({ ...config, root, configFile: false, logLevel: 'silent', plugins: [hostedApp(app, { server: './server.js', worker, node: false })] })
                .then((builder) => builder.buildApp())
                .then(() => readBuildOutput(root)),
        catch: (cause) => new Cause.UnknownError(cause),
    });
    return workers.default;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('hostedApp', (methods) => {
    methods.effect.each([
        { date: '2026-08-03', flags: [], expected: ['enable_request_signal', 'nodejs_compat'] },
        { date: '2026-08-03', flags: ['nodejs_compat', 'disable_request_signal'], expected: ['nodejs_compat', 'disable_request_signal'] },
        { date: '2026-11-17', flags: [], expected: [] },
    ])(
        'adds to $flags the compatibility flags $date lacks',
        Effect.fnUntraced(function* ({ date, flags, expected }) {
            const { config } = yield* build(App.make({ name: 'drawing' }), { compatibilityDate: date, compatibilityFlags: flags });
            assert.deepStrictEqual(config.compatibilityFlags, expected);
        }),
    );

    methods.effect(
        'writes the bindings, objects, domains and asset headers of an app with a page',
        Effect.fnUntraced(function* () {
            const app = App.make({
                name: 'drawing',
                env: { DRAWING_TITLE: App.Binding.Text({ value: 'Library' }), LAYOUT: App.Binding.Json({ value: { rows: 7, columns: 3 } }), DRAWINGS: App.Binding.Sqlite(), EXPORTS: App.Binding.Queue() },
                domains: ['drawing.example'],
                responses: false,
                cache: { publicAsset: CacheControl.make({ public: true, 'max-age': Duration.seconds(19) }), hashedAsset: CacheControl.make({ public: true, 'max-age': Duration.days(1), immutable: true }) },
            });
            const { config, assetsDir } = yield* build(app, { compatibilityDate: '2026-11-17' }, { base: '/gallery/', build: { assetsDir: 'static' } }, { 'index.html': '<!DOCTYPE html><html><head><title>Drawings</title></head><body></body></html>' });
            const object = { type: 'durable-object', storage: 'sqlite' } as const;
            assert.deepInclude(config, {
                name: 'drawing',
                domains: ['drawing.example'],
                observability: { enabled: true, traces: { enabled: true } },
                assets: { runWorkerFirst: ['/'] },
                env: {
                    DRAWING_TITLE: { type: 'text', value: 'Library' },
                    LAYOUT: { type: 'json', value: { rows: 7, columns: 3 } },
                    DRAWINGS: { type: 'd1', name: 'drawing-drawings' },
                    ASSETS: { type: 'assets' },
                    APP_ASSETS_BINDING: { type: 'text', value: 'ASSETS' },
                    APP_ENVIRONMENT: { type: 'text', value: 'production' },
                },
                exports: { ClusterEntity: object, ClusterWorkflow: object, ClusterDurableQueue: object, ClusterSingleton: object },
            });
            const folder = yield* Effect.fromNullishOr(assetsDir);
            assert.strictEqual(yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(folder, '_headers'))), '/gallery/*\n  Cache-Control: public, max-age=19\n/gallery/static/*\n  ! Cache-Control\n  Cache-Control: public, max-age=86400, immutable\n');
        }),
    );

    methods.effect(
        'names no asset binding for an app without a page, and caches its public documents at the edge',
        Effect.fnUntraced(function* () {
            const { config } = yield* build(App.make({ name: 'drawing', cache: { document: CacheControl.make({ public: true, 'max-age': Duration.seconds(19) }) } }), { compatibilityDate: '2026-11-17' });
            assert.deepStrictEqual(Struct.pick(config, ['cache', 'env']), { cache: { enabled: true }, env: { APP_ASSETS_BINDING: { type: 'json', value: null }, APP_ENVIRONMENT: { type: 'text', value: 'production' } } });
        }),
    );

    methods.effect(
        'refuses a schedule of seconds, which Cloudflare cannot fire',
        Effect.fnUntraced(function* () {
            const { cause } = yield* build(App.make({ name: 'drawing', schedules: { poll: '*/10 * * * * *' } }), { compatibilityDate: '2026-11-17' }).pipe(Effect.catchTag('PlatformError', Effect.die), Effect.flip);
            assertInstanceOf(cause, HostingError);
            assert.deepStrictEqual(cause.reason, { _tag: 'Unsupported', fields: ['poll'] });
        }),
    );

    methods.effect(
        'shrinks a Worker and keeps the names its logged stacks show',
        Effect.fnUntraced(function* () {
            const server = `export default {
                fetch: (request) => {
                    const address = new URL(request.url);
                    return new Response(address.pathname + address.search);
                },
            };`;
            const { bundleDir, config } = yield* build(App.make({ name: 'drawing' }), { compatibilityDate: '2026-11-17' }, {}, { 'server.js': server });
            const folder = yield* Effect.fromNullishOr(bundleDir);
            const modules = yield* FileSystem.FileSystem.use((fs) => Effect.forEach(Record.keys(config.manifest?.modules ?? {}), (name) => fs.readFileString(join(folder, name))));
            assert.include(modules.join(''), 'address=new URL(request.url)');
        }),
    );

    methods.effect.each(['DRAWINGS', 'APP_ENVIRONMENT', 'APP_ASSETS_BINDING'])(
        'refuses a Worker setting that redefines %s',
        Effect.fnUntraced(function* (variable) {
            const { cause } = yield* build(App.make({ name: 'drawing', env: { DRAWINGS: App.Binding.Sqlite() } }), { compatibilityDate: '2026-11-17', env: { [variable]: { type: 'text', value: 'different' } } }).pipe(Effect.catchTag('PlatformError', Effect.die), Effect.flip);
            assertInstanceOf(cause, HostingError);
            assert.deepStrictEqual({ reason: cause.reason._tag, subject: cause.subject }, { reason: 'Invalid', subject: `env.${variable}` });
        }),
    );
});
