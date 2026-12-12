import { createServer } from 'node:http';
import { make } from '@effect/platform-node/NodeHttpServer';
import { Cause, Data, Effect, Exit, Match, MutableRef, Option, Record, Scope, Stream } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { NetAddress } from 'effect/net';
import { Extension } from '#/playwright/extension';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEX = /^#[\da-f]{6}$/iu;

// --- [MODELS] --------------------------------------------------------------------------

const RouteResponse = Data.taggedEnum<
    Data.TaggedEnum<{
        Immediate: { readonly status: number; readonly contentType: string; readonly headers: Record.ReadonlyRecord<string, string>; readonly body: string };
        Held: { readonly status: number; readonly contentType: string; readonly headers: Record.ReadonlyRecord<string, string> };
    }>
>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundPort = Match.typeTags<NetAddress.SocketAddress>()({
    InetAddressV4: ({ port }) => Option.some(port),
    InetAddressV6: ({ port }) => Option.some(port),
    UnixPathAddress: () => Option.none<number>(),
});

const respond = RouteResponse.$match({
    Immediate: ({ status, contentType, headers, body }) => HttpServerResponse.text(body, { status, contentType, headers: { 'cache-control': 'no-store', ...headers } }),
    Held: ({ status, contentType, headers }) => HttpServerResponse.stream(Stream.never, { status, contentType, headers: { 'cache-control': 'no-store', ...headers } }),
});

const html = (title: string, body: string, { head = '', headers = {} }: { readonly head?: string; readonly headers?: Record.ReadonlyRecord<string, string> } = {}) =>
    RouteResponse.Immediate({
        status: 200,
        contentType: 'text/html; charset=utf-8',
        headers,
        body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title>${head}<body>${body}</body></html>`,
    });

const listen = Effect.fnUntraced(function* (host: '127.0.0.1' | 'localhost', peerOrigin: () => string) {
    const routes: Record.ReadonlyRecord<string, (url: URL) => ReturnType<typeof RouteResponse.Immediate> | ReturnType<typeof RouteResponse.Held>> = {
        '/': () => html('Fixture', '<main><h1>Fixture</h1><input id="input" aria-label="Input"></main>'),
        '/favicon.ico': () => RouteResponse.Immediate({ status: 204, contentType: 'image/x-icon', headers: {}, body: '' }),
        '/csp-strict': () => html('Strict CSP', '<p>Strict CSP document</p>', { headers: { 'content-security-policy': "default-src 'none'" } }),
        '/csp-sandbox': () => html('Sandboxed CSP', '<p>Sandboxed document</p>', { headers: { 'content-security-policy': 'sandbox allow-scripts' } }),
        '/cross-origin-frame': () => html('Cross-Origin Frame', `<input id="outer-input" aria-label="Outer"><iframe id="cross-origin" title="Cross-origin subframe" src="${peerOrigin()}/frame-inner" width="480" height="240"></iframe>`),
        '/frame-inner': () => html('Inner Frame', '<input id="inner-input" aria-label="Inner"><button id="inner-button" type="button">Focus</button>'),
        '/fullscreen': () => html('Fullscreen', '<button id="enter-fullscreen" type="button">Fullscreen</button><script>document.getElementById("enter-fullscreen").addEventListener("click", () => { void document.documentElement.requestFullscreen(); });</script>'),
        '/svg': () => RouteResponse.Immediate({ status: 200, contentType: 'image/svg+xml; charset=utf-8', headers: {}, body: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><circle cx="60" cy="60" r="48" fill="#9580ff"/></svg>' }),
        '/xml': () => RouteResponse.Immediate({ status: 200, contentType: 'application/xml; charset=utf-8', headers: {}, body: '<?xml version="1.0" encoding="UTF-8"?><document><title>XML Fixture</title><item>Content</item></document>' }),
        '/slow-script': () => html('Slow Script', `<p>${'Painted '.repeat(24)}</p><script src="/slow-script.js"></script><p>After script</p>`),
        '/slow-script.js': () => RouteResponse.Held({ status: 200, contentType: 'text/javascript; charset=utf-8', headers: {} }),
        '/hostile-css': () =>
            html('Hostile CSS', '<p>Hostile CSS</p>', {
                head: '<style>* { all: unset !important; font-size: 5px !important; line-height: 0.5 !important; letter-spacing: 8px !important; z-index: 2147483647 !important; } html { font-size: 40px !important; visibility: hidden !important; text-transform: uppercase !important; }</style>',
            }),
        '/hostile-keys': () =>
            html(
                'Hostile Keys',
                '<input id="hostile-input" aria-label="Hostile"><script>const block = (event) => { event.stopImmediatePropagation(); event.preventDefault(); document.body.dataset.blocked = event.key; }; window.addEventListener("keydown", block, { capture: true }); window.addEventListener("keyup", block, { capture: true });</script>',
            ),
        '/permissions-no-kb': () => html('No Keyboard Map', '<p>Keyboard map disabled</p>', { headers: { 'permissions-policy': 'keyboard-map=()' } }),
        '/backdrop': (url: URL) => {
            const raw = url.searchParams.get('color') ?? '#000000';
            const color = HEX.test(raw) ? raw : '#000000';
            return html(`Backdrop ${color}`, '', { head: `<style>html, body { margin: 0; block-size: 100%; background: ${color}; }</style>` });
        },
    };
    const raw = createServer();
    const server = yield* make(() => raw, { host, port: 0, disablePreemptiveShutdown: true });
    yield* Effect.addFinalizer(() => Effect.sync(() => raw.closeAllConnections()));
    const port = yield* boundPort(server.address).pipe(Effect.fromOption(() => new Cause.UnknownError(server.address, `Fixture server bound no TCP port on ${host}`)));
    const origin = `http://${host}:${port}`;
    yield* server.serve(
        Effect.map(HttpServerRequest.HttpServerRequest, (request) => {
            const parsed = new URL(request.url, origin);
            return Record.get(routes, parsed.pathname).pipe(
                Option.match({
                    onNone: () => RouteResponse.Immediate({ status: 404, contentType: 'text/plain; charset=utf-8', headers: {}, body: 'Not Found' }),
                    onSome: (build) => build(parsed),
                }),
                respond,
            );
        }),
    );
    return { origin };
});

const acquire = Effect.gen(function* () {
    const primaryOrigin = MutableRef.make('');
    const secondary = yield* listen('localhost', () => MutableRef.get(primaryOrigin));
    const primary = yield* listen('127.0.0.1', () => secondary.origin);
    MutableRef.set(primaryOrigin, primary.origin);
    return { origin: primary.origin, crossOrigin: secondary.origin, url: (path: string) => new URL(path, primary.origin).href, crossUrl: (path: string) => new URL(path, secondary.origin).href };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FixtureServer = {
    acquire,
    start: () => {
        const scope = Scope.makeUnsafe();
        const close = () => Effect.runPromise(Scope.close(scope, Exit.void));
        return acquire.pipe(
            Scope.provide(scope),
            Effect.onError(() => Scope.close(scope, Exit.void)),
            Effect.map((endpoints) => ({ ...endpoints, close, [Symbol.asyncDispose]: close })),
            Effect.runPromise,
        );
    },
    test: Extension.test.extend<Record.ReadonlyRecord<never, never>, { readonly fixtures: Effect.Success<typeof acquire> }>({
        fixtures: [({}, use) => Effect.flatMap(acquire, (endpoints) => Effect.promise(() => use(endpoints))).pipe(Effect.scoped, Effect.runPromise), { scope: 'worker' }],
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FixtureServer };
