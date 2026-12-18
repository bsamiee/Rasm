import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { App } from '@rasm/web-hosting/app';
import { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { HostingError } from '@rasm/web-hosting/errors';
import { Context, Duration, Effect, Layer, Schema } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { environment: 'production' as const, bucket: 'drawing-exports', database: 'drawing-db', protect: true, expiry: 3 },
    { environment: 'preview' as const, bucket: 'drawing-exports-preview', database: 'drawing-db-preview', protect: false, expiry: 1 },
])(
    'plans the $environment volume, bucket lifecycle, and environment of an app with one database and one bucket',
    Effect.fnUntraced(function* ({ environment, bucket, database, protect, expiry }) {
        const app = App.make({ name: 'drawing', env: { DB: App.Binding.Sqlite(), EXPORTS: App.Binding.Bucket({ abortMultipartUpload: Duration.days(7), expire: { production: { 'expired/': Duration.days(3) }, preview: { 'expired/': Duration.days(1) } } }) } });
        const plan = yield* planContainer({ app, environment, port: 8093, bundle: 'dist/build', runtime: { version: 'v27.0.0', sourceBase: 'https://releases.example/node/v27.0.0' } });

        assert.deepStrictEqual(
            { context: plan.image.context, env: plan.env, volumes: plan.volumes, buckets: plan.buckets, archives: ['x64', 'arm64'].map((arch) => plan.image.dockerfile.includes(`https://releases.example/node/v27.0.0/node-v27.0.0-linux-${arch}.tar.xz`)) },
            {
                context: { location: 'dist/build' },
                env: { DB: '/data/DB/database.sqlite', EXPORTS: bucket, PORT: '8093', APP_ENVIRONMENT: environment },
                volumes: [{ name: database, target: '/data/DB', protect }],
                buckets: { [bucket]: { protect, abortMultipartUpload: Duration.days(7), expire: { 'expired/': Duration.days(expiry) }, cors: [] } },
                archives: [true, true],
            },
        );
    }),
);

it.layer(layer)('readiness command', (methods) => {
    methods.effect.each([
        { status: 204, exit: 0 },
        { status: 200, exit: 1 },
        { status: 503, exit: 1 },
    ])(
        'exits $exit against a server answering its probe with $status',
        Effect.fnUntraced(function* ({ status, exit }) {
            const services = yield* Layer.build(HttpRouter.serve(HttpRouter.add('GET', App.probes.readiness, HttpServerResponse.empty({ status })), { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest)));
            const { port } = yield* Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Int }))(Context.get(services, HttpServer.HttpServer).address);
            const plan = yield* planContainer({ app: App.make({ name: 'drawing', env: {} }), port, environment: 'preview', bundle: 'dist' });
            const [, program, ...args] = plan.readiness.command;
            const probe = yield* ChildProcessSpawner.ChildProcessSpawner.use((spawner) => spawner.spawn(ChildProcess.make(program, args, { stdin: 'ignore' })));

            assert.strictEqual(yield* probe.exitCode, exit);
        }, Effect.scoped),
    );
});

it.effect.each([
    { port: 0, runtime: {}, subject: 'port' },
    { port: 65_536, runtime: {}, subject: 'port' },
    { port: 8000, runtime: { version: 'nightly' }, subject: 'runtime.version' },
    { port: 8000, runtime: { sourceBase: 'not-a-url' }, subject: 'runtime.sourceBase' },
])(
    'refuses a container whose $subject is out of range or malformed',
    Effect.fnUntraced(function* ({ port, runtime, subject }) {
        const app = App.make({ name: 'drawing', env: {} });
        const failure = yield* Effect.flip(planContainer({ app, port, runtime, environment: 'production', bundle: 'dist' }));
        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject });
    }),
);

it.effect(
    'refuses a KV binding, which a container cannot provide',
    Effect.fnUntraced(function* () {
        const app = App.make({ name: 'drawing', env: { CACHE: App.Binding.Kv() } });
        const failure = yield* Effect.flip(planContainer({ app, port: 8000, environment: 'preview', bundle: 'dist' }));
        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject }, { reason: { _tag: 'Unsupported', fields: ['Kv'] }, subject: 'drawing.CACHE' });
    }),
);
