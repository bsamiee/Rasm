import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Mount } from '@rasm/web-hosting/mount';
import { ConfigProvider, Duration, Effect, Layer, Ref, Result } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeMount = Mount.make(() =>
    Effect.succeed({
        runtime: { sqlite: () => Effect.die('Unexpected SQLite binding'), bucket: () => Effect.die('Unexpected bucket binding'), postgres: () => Effect.die('Unexpected Postgres binding') },
        services: Layer.merge(Renderer.layer({ readTemplate: () => Effect.die('Unexpected template request') }), FetchHttpClient.layer),
        router: HttpRouter.middleware<{ provides: Mount }>()((effect) => Effect.provideService(effect, Mount, { waitUntil: () => Effect.void }), { global: true }),
    }),
);

const serve = (mount: Pick<ReturnType<typeof makeMount<App['env'], never>>, 'served'>) =>
    Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(mount.served.pipe(Layer.provide(HttpServer.layerServices), Layer.provide(ConfigProvider.layer(ConfigProvider.fromUnknown({})))), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it('derives resource names for both environments at the preview length limit', () => {
    const name = 'a'.repeat(47);
    const app = App.make({ name, env: { DATA_DB: App.Binding.Sqlite() } });
    assert.strictEqual(app.resourceName('production', 'DATA_DB'), `${name}-data-db`);
    assert.strictEqual(app.resourceName('preview', 'DATA_DB'), `${name}-data-db-preview`);
    assert.strictEqual(app.resourceName('preview', 'DATA_DB').length, 63);
});

it.each([
    { name: 'a'.repeat(56), env: {}, subject: 'name' },
    { name: 'a'.repeat(48), env: { DATA_DB: App.Binding.Sqlite() }, subject: 'env.DATA_DB' },
    { name: 'drawing-', env: {}, subject: 'name' },
    { name: 'drawing', env: { APP_ENVIRONMENT: App.Binding.Text({ value: 'preview' }) }, subject: 'env.APP_ENVIRONMENT' },
    { name: 'drawing', env: { APP_ASSETS_BINDING: App.Binding.Text({ value: 'assets' }) }, subject: 'env.APP_ASSETS_BINDING' },
    { name: 'drawing', env: { DATA__DB: App.Binding.Sqlite() }, subject: 'env.DATA__DB' },
])('rejects invalid declaration $subject for $name', ({ name, env, subject }) => {
    const failure = Result.try(() => App.make({ name, env })).pipe(Result.flip, Result.getOrThrow);
    assertInstanceOf(failure, HostingError);
    assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject });
});

it.effect(
    'keeps liveness independent from readiness and rejects readiness while draining',
    Effect.fnUntraced(function* () {
        const ready = yield* Ref.make(true);
        const mount = makeMount(App.make({ name: 'drawing', env: {} }), () => Layer.empty, {
            readiness: Ref.get(ready).pipe(
                Effect.filterOrFail(
                    (available) => available,
                    () => HostingError.of({ _tag: 'Unavailable' }, 'database'),
                ),
                Effect.asVoid,
            ),
        });
        const { handler } = yield* serve(mount);
        const request = (probe: string) => Effect.promise(() => handler(new Request(`https://drawing.example${probe}`)));
        assert.strictEqual((yield* request('/readyz')).status, 204);
        yield* Ref.set(ready, false);
        assert.strictEqual((yield* request('/readyz')).status, 503);
        assert.strictEqual((yield* request('/livez')).status, 204);
        yield* Ref.set(ready, true);
        assert.strictEqual((yield* request('/readyz')).status, 204);
        yield* mount.draining;
        assert.strictEqual((yield* request('/readyz')).status, 503);
        assert.strictEqual((yield* request('/livez')).status, 204);
    }),
);

it.effect(
    'applies the API cache policy without replacing route-specific response headers',
    Effect.fnUntraced(function* () {
        const app = App.make({ name: 'drawing', env: { TITLE: App.Binding.Text({ value: 'Architecture' }) }, cache: { api: { public: true, 'max-age': Duration.seconds(17) } } });
        const mount = makeMount(app, ({ TITLE }) => HttpRouter.addAll([HttpRouter.route('GET', '/drawing', HttpServerResponse.text(TITLE)), HttpRouter.route('GET', '/download', HttpServerResponse.text('Export', { headers: { 'Cache-Control': 'no-store' } }))]));
        const { handler } = yield* serve(mount);
        const drawing = yield* Effect.promise(() => handler(new Request('https://drawing.example/drawing')));
        const download = yield* Effect.promise(() => handler(new Request('https://drawing.example/download')));
        assert.strictEqual(yield* Effect.promise(() => drawing.text()), 'Architecture');
        assert.strictEqual(drawing.headers.get('cache-control'), 'public, max-age=17');
        assert.strictEqual(download.headers.get('cache-control'), 'no-store');
    }),
);

it.effect.each([
    { reason: { _tag: 'Unavailable' } as const, status: 503, title: 'Service Unavailable' },
    { reason: { _tag: 'Limited' } as const, status: 429, title: 'Too Many Requests' },
    { reason: { _tag: 'Invalid' } as const, status: 500, title: 'Internal Server Error' },
])(
    'maps $reason._tag to HTTP $status Problem Details',
    Effect.fnUntraced(function* ({ reason, status, title }) {
        const mount = makeMount(App.make({ name: 'drawing', env: {} }), () => HttpRouter.add('GET', '/drawing', HostingError.of(reason, 'drawing')));
        const { handler } = yield* serve(mount);
        const response = yield* Effect.promise(() => handler(new Request('https://drawing.example/drawing')));
        assert.strictEqual(response.status, status);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { type: 'about:blank', status, title });
    }),
);
