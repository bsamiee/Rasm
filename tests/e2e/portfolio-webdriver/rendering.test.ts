import { createServer } from 'node:http';
import { isDeepStrictEqual } from 'node:util';
import { layer as listening } from '@effect/platform-node/NodeHttpServer';
import { assert, layer } from '@effect/vitest';
import { Rendering } from '@rasm/test-portfolio/rendering';
import { Published } from '@rasm/test-portfolio/served';
import { Context, Effect, Layer, Schedule } from 'effect';
import { HttpClient, HttpClientRequest, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { Builder, type WebDriver } from 'selenium-webdriver';
import BrowsingContext from 'selenium-webdriver/bidi/browsingContext.js';
import { Options } from 'selenium-webdriver/firefox.js';

// --- [SERVICES] ------------------------------------------------------------------------

class Site extends Context.Service<Site, Readonly<Record<Rendering['viewer'], string>>>()('@rasm/test-portfolio-webdriver/rendering.test/Site') {
    static readonly layer = Effect.gen(function* () {
        const [client, server, { origin }] = yield* Effect.all([HttpClient.HttpClient, HttpServer.HttpServer, Published.serve]);
        yield* Published.publish(origin, Rendering.content);
        yield* HttpServerRequest.HttpServerRequest.pipe(
            Effect.flatMap((request) => client.execute(HttpServerRequest.toClientRequest(request).pipe(HttpClientRequest.setUrl(new URL(request.url, origin)), HttpClientRequest.setHeaders(Published.OWNER)))),
            Effect.map(HttpServerResponse.fromClientResponse),
            HttpServer.serveEffect(),
        );
        return { visitor: origin, owner: HttpServer.formatAddress(server.address) };
    }).pipe(Layer.effect(Site), Layer.provide(listening(createServer, { host: '127.0.0.1', port: 0 })), Layer.provide(Published.platform));
}

class Session extends Context.Service<Session, { readonly driver: WebDriver; readonly viewed: Awaited<ReturnType<typeof BrowsingContext>> }>()('@rasm/test-portfolio-webdriver/rendering.test/Session') {
    static readonly layer = Effect.gen(function* () {
        const driver = yield* Effect.acquireRelease(
            Effect.promise(() => new Builder().disableEnvironmentOverrides().withCapabilities(new Options().addArguments('-headless').enableBidi()).build()),
            (held) => Effect.promise(() => held.quit()),
        );
        return { driver, viewed: yield* Effect.promise(() => driver.getWindowHandle().then((browsingContextId) => BrowsingContext(driver, { browsingContextId }))) };
    }).pipe(Layer.effect(Session));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.mergeAll(Site.layer, Session.layer), { excludeTestServices: true })('the portfolio in Firefox', (it) => {
    it.effect.each(Rendering.cases.filter(({ gecko }) => gecko))(
        '$viewer at $width: $shows',
        Effect.fnUntraced(function* ({ viewer, path, width, read, expected }: Rendering) {
            const [site, { driver, viewed }] = yield* Effect.all([Site, Session]);
            yield* Effect.promise(() => driver.get('about:blank'));
            yield* Effect.promise(() => viewed.setViewport(width, 900));
            yield* Effect.promise(() => driver.get(new URL(path, site[viewer]).href));
            const seen = yield* Effect.promise(() => driver.executeScript(read)).pipe(Effect.repeat({ until: (value) => isDeepStrictEqual(value, expected), schedule: Schedule.upTo(Schedule.spaced('50 millis'), { duration: '10 seconds' }) }));
            assert.deepStrictEqual(seen, expected);
        }),
    );
});
