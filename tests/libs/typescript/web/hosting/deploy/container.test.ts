import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { App } from '@rasm/web-hosting/app';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { HostingError } from '@rasm/web-hosting/errors';
import { Duration, Effect } from 'effect';
import { expect } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { environment: 'production' as const, bucket: 'drawing-exports', database: 'drawing-db', protect: true, expiry: 3 },
    { environment: 'preview' as const, bucket: 'drawing-exports-preview', database: 'drawing-db-preview', protect: false, expiry: 1 },
])(
    'plans storage, archive sources, and readiness for $environment',
    Effect.fnUntraced(function* ({ environment, bucket, database, protect, expiry }) {
        const app = App.make({ name: 'drawing', env: { DB: App.Binding.Sqlite(), EXPORTS: App.Binding.Bucket({ abortMultipartUpload: Duration.days(7), expire: { production: { 'expired/': Duration.days(3) }, preview: { 'expired/': Duration.days(1) } } }) } });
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
