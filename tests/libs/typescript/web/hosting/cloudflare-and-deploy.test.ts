import { mkdtempDisposableSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { App } from '@rasm/web-hosting/app';
import { cloudflareConfig } from '@rasm/web-hosting/cloudflare/worker-config.node';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { HostingError } from '@rasm/web-hosting/errors';
import { assetHeaders } from '@rasm/web-hosting/vite/asset-headers.node';
import { Duration, Effect, Result } from 'effect';
import { build } from 'vite';
import { expect } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { date: '2026-08-03', flags: [], expected: ['enable_request_signal', 'nodejs_als'] },
    { date: '2026-08-04', flags: [], expected: ['enable_request_signal'] },
    { date: '2026-11-16', flags: ['nodejs_compat'], expected: ['nodejs_compat', 'enable_request_signal'] },
    { date: '2026-11-17', flags: [], expected: [] },
    { date: '2026-08-03', flags: ['nodejs_als', 'enable_request_signal'], expected: ['nodejs_als', 'enable_request_signal'] },
    { date: '2026-08-03', flags: ['disable_request_signal'], expected: ['disable_request_signal', 'nodejs_als'] },
])('selects non-duplicated compatibility flags for $date and $flags', ({ date, flags, expected }) => {
    const app = App.make({ name: 'drawing', env: {} });
    assert.deepStrictEqual(cloudflareConfig(app, { compatibilityDate: date, compatibilityFlags: flags }).worker.compatibilityFlags, expected);
});

it('declares application and static asset bindings when static assets are configured', () => {
    const app = App.make({
        name: 'drawing',
        env: {
            DRAWING_TITLE: App.Binding.Text({ value: 'Library' }),
            LAYOUT: App.Binding.Json({ value: { rows: 7, columns: 3 } }),
            DRAWINGS: App.Binding.Sqlite(),
        },
    });
    const { worker } = cloudflareConfig(app, { compatibilityDate: '2026-11-17', assets: { htmlHandling: 'none' } });
    assert.strictEqual(worker.name, 'drawing');
    assert.deepInclude(worker.env, {
        DRAWING_TITLE: { type: 'text', value: 'Library' },
        LAYOUT: { type: 'json', value: { rows: 7, columns: 3 } },
        DRAWINGS: { type: 'd1', name: 'drawing-drawings' },
        ASSETS: { type: 'assets' },
        APP_ASSETS_BINDING: { type: 'text', value: 'ASSETS' },
        APP_ENVIRONMENT: { type: 'text', value: 'production' },
    });
});

it('does not advertise an asset binding when no static assets are deployed and enables shared caching for public documents', () => {
    const app = App.make({ name: 'drawing', env: {}, cache: { document: { public: true, 'max-age': Duration.seconds(19) } } });
    const { worker } = cloudflareConfig(app, { compatibilityDate: '2026-11-17' });
    assert.deepStrictEqual(worker.env?.['APP_ASSETS_BINDING'], { type: 'json', value: null });
    assert.notProperty(worker.env, 'ASSETS');
    assert.deepStrictEqual(worker.cache, { enabled: true });
});

it.each(['DRAWINGS', 'APP_ENVIRONMENT', 'APP_ASSETS_BINDING'])('refuses a conflicting worker binding $variable', (variable) => {
    const app = App.make({ name: 'drawing', env: { DRAWINGS: App.Binding.Sqlite() } });
    const failure = Result.try(() => cloudflareConfig(app, { compatibilityDate: '2026-11-17', env: { [variable]: { type: 'text', value: 'different' } } })).pipe(Result.flip, Result.getOrThrow);
    assertInstanceOf(failure, HostingError);
    assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject: `env.${variable}` });
});

it.effect.each([
    { environment: 'production' as const, bucket: 'drawing-exports', database: 'drawing-db', protect: true, expiry: 3 },
    { environment: 'preview' as const, bucket: 'drawing-exports-preview', database: 'drawing-db-preview', protect: false, expiry: 1 },
])(
    'plans storage, archive sources, and readiness for $environment',
    Effect.fnUntraced(function* ({ environment, bucket, database, protect, expiry }) {
        const app = App.make({
            name: 'drawing',
            env: {
                DB: App.Binding.Sqlite(),
                EXPORTS: App.Binding.Bucket({ abortMultipartUpload: Duration.days(7), expire: { production: { 'expired/': Duration.days(3) }, preview: { 'expired/': Duration.days(1) } } }),
            },
        });
        const plan = yield* planContainer({ app, environment, port: 8093, bundle: 'dist/build', runtime: { version: 'v27.0.0', sourceBase: 'https://releases.example/node/v27.0.0' } });
        assert.deepStrictEqual(plan.image.context, { location: 'dist/build' });
        assert.include(plan.image.dockerfile, 'ADD --unpack=true https://releases.example/node/v27.0.0/node-v27.0.0-linux-x64.tar.xz /');
        assert.include(plan.image.dockerfile, 'ADD --unpack=true https://releases.example/node/v27.0.0/node-v27.0.0-linux-arm64.tar.xz /');
        assert.include(plan.image.dockerfile, 'EXPOSE 8093');
        assert.deepStrictEqual<unknown>(plan.env, { DB: '/data/DB/database.sqlite', EXPORTS: bucket, PORT: '8093', APP_ENVIRONMENT: environment });
        assert.deepStrictEqual(plan.volumes, [{ name: database, target: '/data/DB', protect }]);
        assert.deepStrictEqual(plan.buckets, { [bucket]: { protect, abortMultipartUpload: Duration.days(7), expire: { 'expired/': Duration.days(expiry) }, cors: [] } });
        assert.strictEqual(plan.readiness.path, '/readyz');

        expect(plan.readiness.command[4]).toContain('http://127.0.0.1:8093/readyz');
        expect(plan.readiness.command[4]).toContain('response.status !== 204');
    }),
);

it.effect.each([
    { port: 0, runtime: {}, subject: 'port' },
    { port: 65_536, runtime: {}, subject: 'port' },
    { port: 8000, runtime: { version: 'nightly' }, subject: 'runtime.version' },
    { port: 8000, runtime: { sourceBase: 'not-a-url' }, subject: 'runtime.sourceBase' },
])(
    'rejects an invalid container $subject',
    Effect.fnUntraced(function* ({ port, runtime, subject }) {
        const app = App.make({ name: 'drawing', env: {} });
        const failure = yield* Effect.flip(planContainer({ app, port, runtime, environment: 'production', bundle: 'dist' }));
        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject });
    }),
);

it.effect(
    'refuses a KV binding on containers that cannot provide it',
    Effect.fnUntraced(function* () {
        const app = App.make({ name: 'drawing', env: { CACHE: App.Binding.Kv() } });
        const failure = yield* Effect.flip(planContainer({ app, port: 8000, environment: 'preview', bundle: 'dist' }));
        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject }, { reason: { _tag: 'Unsupported', fields: ['Kv'] }, subject: 'drawing.CACHE' });
    }),
);

it('writes the static asset header manifest using the configured Vite base and asset directory', async () => {
    using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-hosting-vite-'));
    const entry = join(folder.path, 'index.html');
    await writeFile(entry, '<!doctype html><html><head><title>Drawings</title></head><body></body></html>');
    const app = App.make({ name: 'drawing', env: {}, responses: false, cache: { publicAsset: { public: true, 'max-age': Duration.seconds(19) }, hashedAsset: { public: true, 'max-age': Duration.days(1), immutable: true } } });
    const output = await build({ configFile: false, root: folder.path, base: '/gallery/', logLevel: 'silent', plugins: [assetHeaders(app)], build: { write: false, assetsDir: 'static' } });
    assert('output' in output);
    const headers = output.output.find((file) => file.fileName === '_headers');
    assert(headers?.type === 'asset');
    assert.strictEqual(headers.source, '/gallery/*\n  Cache-Control: public, max-age=19\n/gallery/static/*\n  ! Cache-Control\n  Cache-Control: public, max-age=86400, immutable\n');
});
