import { assert, expect, it } from '@effect/vitest';
import { CacheControl } from '@rasm/http/message/cache-control';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { WebHost } from '@rasm/web-hosting/host';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { ConfigProvider, Duration, Effect, Layer, Logger, Number, Queue, Redacted, Ref } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const makeHost = WebHost.runtime(() =>
    Effect.succeed({
        bindings: () => ({}),
        services: HtmlRenderer.layer(() => Effect.die('Unexpected template request')).pipe(Layer.merge(FetchHttpClient.layer)),
        router: HttpRouter.middleware<{ provides: WebHost }>()((effect) => Effect.provideService(effect, WebHost, { waitUntil: () => Effect.void, purge: () => Effect.void }), { global: true }),
    }),
);

const serve = ({ appLayer, state }: Pick<ReturnType<typeof makeHost<App['env'], App['access'], App['schedules'], HostingError>>, 'appLayer' | 'state'>) =>
    Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(appLayer.pipe(Layer.provide([state, HttpServer.layerServices, ConfigProvider.layer(ConfigProvider.fromUnknown({ SENDER: 'whsec' }))])), { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps liveness independent from dependency failure and draining readiness',
    Effect.fnUntraced(function* () {
        const ready = yield* Ref.make(true);
        const host = makeHost(App.make({ name: 'drawing' }), () => Layer.empty, {
            readiness: Ref.get(ready).pipe(
                Effect.filterOrFail(
                    (available) => available,
                    () => HostingError.of({ _tag: 'Unavailable' }, 'database'),
                ),
                Effect.asVoid,
            ),
        });
        const launch = yield* Layer.build(host.state);
        const logged = yield* Queue.unbounded<unknown>();
        const logger = Logger.layer([Logger.map(Logger.formatStructured, ({ level, message }) => Queue.offerUnsafe(logged, [level, message]))]);
        const { handler } = yield* serve({ appLayer: Layer.provideMerge(host.appLayer, logger), state: Layer.succeedContext(launch) });
        const states = [Effect.void, Ref.set(ready, false), Ref.set(ready, true), Effect.provide(WebHost.drain, launch)];
        const probes = Effect.forEach(['/readyz', '/livez'], (path) => Effect.promise(() => handler(new Request(`https://drawing.example${path}`)).then(({ status }) => status)));
        assert.deepStrictEqual(yield* Effect.forEach(states, (state) => Effect.andThen(state, probes)), [
            [204, 204],
            [503, 204],
            [204, 204],
            [503, 204],
        ]);

        expect(yield* Queue.clear(logged)).toMatchObject([['WARN', { message: 'database: unavailable' }]]);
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
        const host = makeHost(App.make({ name: 'drawing' }), () => HttpRouter.add('GET', '/drawing', HostingError.of({ _tag: 'RateLimited', retryAfter: Duration.millis(1500) }, 'drawing')));
        const { handler } = yield* serve(host);
        const response = yield* Effect.promise(() => handler(new Request('https://drawing.example/drawing')));
        assert.strictEqual(response.status, 429);
        assert.strictEqual(response.headers.get('content-type'), 'application/problem+json');
        assert.strictEqual(response.headers.get('retry-after'), '2');
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { type: 'about:blank', status: 429, title: 'Too Many Requests' });
    }),
);

it.effect(
    'hands routes a webhook with its path and secret, and runs a schedule by its declared name',
    Effect.fnUntraced(function* () {
        const runs = yield* Ref.make(0);
        const app = App.make({ name: 'drawing', env: { SENDER: App.Binding.Webhook({ path: '/sender' }) }, schedules: { archive: '0 3 * * *' } });
        const host = makeHost(app, ({ SENDER: { path, secret } }, { archive }) => Layer.merge(HttpRouter.add('GET', path, HttpServerResponse.text(Redacted.value(secret))), Layer.effectDiscard(archive(Ref.update(runs, Number.increment)))));
        const state = Layer.succeedContext(yield* Layer.build(host.state));
        const { handler } = yield* serve({ appLayer: host.appLayer, state });
        const response = yield* Effect.promise(() => handler(new Request('https://drawing.example/sender')));
        assert.strictEqual(yield* Effect.promise(() => response.text()), 'whsec');
        yield* Effect.provide(WebHost.trigger(['archive']), state);
        assert.strictEqual(yield* Ref.get(runs), 1);
    }),
);

it.effect(
    'leaves the address of sign-in to an app that declares no access, in development too',
    Effect.fnUntraced(function* () {
        const { appLayer, state } = makeHost(App.make({ name: 'drawing' }), () => HttpRouter.add('GET', '/signin', HttpServerResponse.text('Sign in at the desk')));
        const { handler } = yield* serve({ appLayer: Layer.provide(appLayer, ConfigProvider.layer(ConfigProvider.fromUnknown({ APP_DEVELOPMENT: 'true' }))), state });
        const [signIn, signOut] = yield* Effect.forEach(['signin', 'signout'], (path) => Effect.promise(() => handler(new Request(`https://drawing.example/${path}`)).then(async (response) => [response.status, await response.text()])));
        assert.deepStrictEqual([signIn, signOut?.[0]], [[200, 'Sign in at the desk'], 404]);
    }),
);

it.effect(
    'fails to start an app that hands a declared schedule no task',
    Effect.fnUntraced(function* () {
        const host = makeHost(App.make({ name: 'drawing', schedules: { archive: '0 3 * * *' } }), () => Layer.empty);
        const { handler } = yield* serve(host);
        yield* Effect.promise(() => expect(handler(new Request('https://drawing.example/livez'))).rejects.toMatchObject({ reason: { _tag: 'Missing' }, subject: 'schedules.archive' }));
    }),
);
