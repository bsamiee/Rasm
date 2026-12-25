import { assert, it } from '@effect/vitest';
import { CacheControl } from '@rasm/http/message/cache-control';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { WebHost, WebHostState } from '@rasm/web-hosting/host';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { ConfigProvider, Context, Duration, Effect, Layer, Ref } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const makeHost = WebHost.make(() =>
    Effect.succeed({
        bindings: () => ({}),
        services: HtmlRenderer.make(() => Effect.die('Unexpected template request')).pipe(Layer.effect(HtmlRenderer), Layer.merge(FetchHttpClient.layer)),
        router: HttpRouter.middleware<{ provides: WebHost }>()((effect) => Effect.provideService(effect, WebHost, { waitUntil: () => Effect.void }), { global: true }),
    }),
);

const serve = ({ appLayer, state }: Pick<ReturnType<typeof makeHost<App['env'], never>>, 'appLayer' | 'state'>) =>
    Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(appLayer.pipe(Layer.provide([state, HttpServer.layerServices, ConfigProvider.layer(ConfigProvider.fromUnknown({}))])), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps liveness independent from dependency failure and draining readiness',
    Effect.fnUntraced(function* () {
        const ready = yield* Ref.make(true);
        const host = makeHost(App.make({ name: 'drawing', env: {} }), () => Layer.empty, {
            readiness: Ref.get(ready).pipe(
                Effect.filterOrFail(
                    (available) => available,
                    () => HostingError.of({ _tag: 'Unavailable' }, 'database'),
                ),
                Effect.asVoid,
            ),
        });
        const launch = yield* Layer.build(host.state);
        const { handler } = yield* serve({ appLayer: host.appLayer, state: Layer.succeedContext(launch) });
        const states = [Effect.void, Ref.set(ready, false), Ref.set(ready, true), Ref.set(Context.get(launch, WebHostState).draining, true)];
        const probes = Effect.forEach(['/readyz', '/livez'], (path) => Effect.promise(() => handler(new Request(`https://drawing.example${path}`)).then(({ status }) => status)));
        assert.deepStrictEqual(yield* Effect.forEach(states, (state) => Effect.andThen(state, probes)), [
            [204, 204],
            [503, 204],
            [204, 204],
            [503, 204],
        ]);
    }),
);

it.effect(
    'applies the API cache policy without replacing route-specific response headers',
    Effect.fnUntraced(function* () {
        const app = App.make({ name: 'drawing', env: { TITLE: App.Binding.Text({ value: 'Architecture' }) }, cache: { api: CacheControl.make({ public: true, 'max-age': Duration.seconds(17) }) } });
        const host = makeHost(app, ({ TITLE }) => HttpRouter.addAll([HttpRouter.route('GET', '/drawing', HttpServerResponse.text(TITLE)), HttpRouter.route('GET', '/download', HttpServerResponse.text('Export', { headers: { 'Cache-Control': 'no-store' } }))]));
        const { handler } = yield* serve(host);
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
        const host = makeHost(App.make({ name: 'drawing', env: {} }), () => HttpRouter.add('GET', '/drawing', HostingError.of({ _tag: 'RateLimited' }, 'drawing')));
        const { handler } = yield* serve(host);
        const response = yield* Effect.promise(() => handler(new Request('https://drawing.example/drawing')));
        assert.strictEqual(response.status, 429);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { type: 'about:blank', status: 429, title: 'Too Many Requests' });
    }),
);
