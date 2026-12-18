import { assert, it } from '@effect/vitest';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Mount } from '@rasm/web-hosting/mount';
import { ConfigProvider, Duration, Effect, Layer, Ref } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeMount = Mount.make(() =>
    Effect.succeed({
        runtime: { sqlite: () => Effect.die('Unexpected SQLite binding'), bucket: () => Effect.die('Unexpected bucket binding'), postgres: () => Effect.die('Unexpected Postgres binding') },
        services: Renderer.make(() => Effect.die('Unexpected template request')).pipe(Layer.effect(Renderer), Layer.merge(FetchHttpClient.layer)),
        router: HttpRouter.middleware<{ provides: Mount }>()((effect) => Effect.provideService(effect, Mount, { waitUntil: () => Effect.void }), { global: true }),
    }),
);

const serve = ({ served, schedules }: Pick<ReturnType<typeof makeMount<App['env'], never>>, 'served' | 'schedules'>) =>
    Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(served.pipe(Layer.provide([schedules, HttpServer.layerServices, ConfigProvider.layer(ConfigProvider.fromUnknown({}))])), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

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

it.effect(
    'answers a hosting failure with the Problem Details of its HTTP status',
    Effect.fnUntraced(function* () {
        const mount = makeMount(App.make({ name: 'drawing', env: {} }), () => HttpRouter.add('GET', '/drawing', HostingError.of({ _tag: 'Limited' }, 'drawing')));
        const { handler } = yield* serve(mount);
        const response = yield* Effect.promise(() => handler(new Request('https://drawing.example/drawing')));
        assert.strictEqual(response.status, 429);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { type: 'about:blank', status: 429, title: 'Too Many Requests' });
    }),
);
