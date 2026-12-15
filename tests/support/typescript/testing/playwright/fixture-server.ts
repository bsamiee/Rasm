import { createServer } from 'node:http';
import { make } from '@effect/platform-node/NodeHttpServer';
import { Cause, Effect, Exit, Match, Option, Record, Scope, Stream } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { NetAddress } from 'effect/net';
import { Extension } from '#/playwright/extension';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEX = /^#[\da-f]{6}$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundPort = Match.typeTags<NetAddress.SocketAddress>()({
    InetAddressV4: ({ port }) => Option.some(port),
    InetAddressV6: ({ port }) => Option.some(port),
    UnixPathAddress: () => Option.none<number>(),
});

const html = (title: string, body: string, { head = '', headers = {} }: { readonly head?: string; readonly headers?: Record.ReadonlyRecord<string, string> } = {}) =>
    HttpServerResponse.text(`<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title>${head}<body>${body}</body></html>`, { contentType: 'text/html; charset=utf-8', headers });

const routes: Record.ReadonlyRecord<string, (url: URL, peer: string) => HttpServerResponse.HttpServerResponse> = {
    '/': () => html('Fixture', '<main><h1>Fixture</h1><input id="input" aria-label="Input"></main>'),
    '/favicon.ico': () => HttpServerResponse.empty({ status: 204, headers: { 'content-type': 'image/x-icon' } }),
    '/csp-strict': () => html('Strict CSP', '<p>Strict CSP document</p>', { headers: { 'content-security-policy': "default-src 'none'" } }),
    '/csp-sandbox': () => html('Sandboxed CSP', '<p>Sandboxed document</p>', { headers: { 'content-security-policy': 'sandbox allow-scripts' } }),
    '/cross-origin-frame': (_, peer) => html('Cross-Origin Frame', `<input id="outer-input" aria-label="Outer"><iframe id="cross-origin" title="Cross-origin subframe" src="${new URL('/frame-inner', peer).href}" width="480" height="240"></iframe>`),
    '/frame-inner': () => html('Inner Frame', '<input id="inner-input" aria-label="Inner"><button id="inner-button" type="button">Focus</button>'),
    '/fullscreen': () => html('Fullscreen', '<button id="enter-fullscreen" type="button">Fullscreen</button><script>document.getElementById("enter-fullscreen").addEventListener("click", () => { void document.documentElement.requestFullscreen(); });</script>'),
    '/svg': () => HttpServerResponse.text('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><circle cx="60" cy="60" r="48" fill="#9580ff"/></svg>', { contentType: 'image/svg+xml; charset=utf-8' }),
    '/xml': () => HttpServerResponse.text('<?xml version="1.0" encoding="UTF-8"?><document><title>XML Fixture</title><item>Content</item></document>', { contentType: 'application/xml; charset=utf-8' }),
    '/slow-script': () => html('Slow Script', `<p>${'Painted '.repeat(24)}</p><script src="/slow-script.js"></script><p>After script</p>`),
    '/slow-script.js': () => HttpServerResponse.stream(Stream.never, { contentType: 'text/javascript; charset=utf-8' }),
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

const listen = Effect.fnUntraced(function* (host: '127.0.0.1' | 'localhost') {
    const raw = createServer();
    const server = yield* make(() => raw, { host, port: 0, disablePreemptiveShutdown: true });
    yield* Effect.addFinalizer(() => Effect.sync(() => raw.closeAllConnections()));
    const port = yield* boundPort(server.address).pipe(Effect.fromOption(() => new Cause.UnknownError(server.address, `Fixture server bound no TCP port on ${host}`)));
    return { server, origin: `http://${host}:${port}` };
});

const acquire = Effect.gen(function* () {
    const [primary, secondary] = yield* Effect.all([listen('127.0.0.1'), listen('localhost')]);
    yield* Effect.forEach(
        [
            [primary, secondary.origin],
            [secondary, primary.origin],
        ] as const,
        ([{ server, origin }, peer]) =>
            server.serve(
                Effect.map(HttpServerRequest.HttpServerRequest, ({ url }) => {
                    const request = new URL(url, origin);
                    return Record.get(routes, request.pathname).pipe(Option.match({ onNone: () => HttpServerResponse.text('Not Found', { status: 404 }), onSome: (build) => build(request, peer) }), HttpServerResponse.setHeader('cache-control', 'no-store'));
                }),
            ),
        { discard: true },
    );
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
            Effect.onExitIf(Exit.isFailure, (exit) => Scope.close(scope, exit)),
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
