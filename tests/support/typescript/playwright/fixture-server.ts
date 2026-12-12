import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { Cause, Effect, Exit, MutableRef, Option, Record, Scope } from 'effect';
import { Extension } from '#/playwright/extension';

// --- [TYPES] ---------------------------------------------------------------------------

interface FixtureRouteResponse {
    readonly status?: number;
    readonly contentType: string;
    readonly headers?: Record.ReadonlyRecord<string, string>;
    readonly body: string;
    readonly hold?: boolean;
}

interface FixtureEndpoints {
    readonly origin: string;
    readonly crossOrigin: string;
    readonly url: (path: string) => string;
    readonly crossUrl: (path: string) => string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEX = /^#[\da-f]{6}$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const html = (title: string, body: string, options?: { readonly head?: string; readonly headers?: Record.ReadonlyRecord<string, string> }): FixtureRouteResponse => ({
    contentType: 'text/html; charset=utf-8',
    ...(options?.headers === undefined ? {} : { headers: options.headers }),
    body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title>${options?.head ?? ''}<body>${body}</body></html>`,
});

const listen = (host: '127.0.0.1' | 'localhost', peerOrigin: () => string) => {
    const routes: Record.ReadonlyRecord<string, (url: URL) => FixtureRouteResponse> = {
        '/': () => html('Fixture', '<main><h1>Fixture</h1><input id="input" aria-label="Input"></main>'),
        '/favicon.ico': () => ({ status: 204, contentType: 'image/x-icon', body: '' }),
        '/csp-strict': () => html('Strict CSP', '<p>Strict CSP document</p>', { headers: { 'content-security-policy': "default-src 'none'" } }),
        '/csp-sandbox': () => html('Sandboxed CSP', '<p>Sandboxed document</p>', { headers: { 'content-security-policy': 'sandbox allow-scripts' } }),
        '/cross-origin-frame': () => html('Cross-Origin Frame', `<input id="outer-input" aria-label="Outer"><iframe id="cross-origin" title="Cross-origin subframe" src="${peerOrigin()}/frame-inner" width="480" height="240"></iframe>`),
        '/frame-inner': () => html('Inner Frame', '<input id="inner-input" aria-label="Inner"><button id="inner-button" type="button">Focus</button>'),
        '/fullscreen': () => html('Fullscreen', '<button id="enter-fullscreen" type="button">Fullscreen</button><script>document.getElementById("enter-fullscreen").addEventListener("click", () => { void document.documentElement.requestFullscreen(); });</script>'),
        '/svg': () => ({ contentType: 'image/svg+xml; charset=utf-8', body: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><circle cx="60" cy="60" r="48" fill="#9580ff"/></svg>' }),
        '/xml': () => ({ contentType: 'application/xml; charset=utf-8', body: '<?xml version="1.0" encoding="UTF-8"?><document><title>XML Fixture</title><item>Content</item></document>' }),
        '/slow-script': () => html('Slow Script', `<p>${'Painted '.repeat(24)}</p><script src="/slow-script.js"></script><p>After script</p>`),
        '/slow-script.js': () => ({ contentType: 'text/javascript; charset=utf-8', body: '', hold: true }),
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
        '/backdrop': (url) => {
            const raw = url.searchParams.get('color') ?? '#000000';
            const color = HEX.test(raw) ? raw : '#000000';
            return html(`Backdrop ${color}`, '', { head: `<style>html, body { margin: 0; block-size: 100%; background: ${color}; }</style>` });
        },
    };
    const handler = (request: IncomingMessage, response: ServerResponse) => {
        const parsed = new URL(request.url ?? '/', `http://${host}`);
        const match = Record.get(routes, parsed.pathname);
        if (Option.isNone(match)) {
            response.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
            response.end('Not Found');
            return;
        }
        const spec = match.value(parsed);
        response.writeHead(spec.status ?? 200, { 'content-type': spec.contentType, 'cache-control': 'no-store', ...spec.headers });
        if (spec.hold === true) {
            request.on('close', () => {
                response.destroy();
            });
            return;
        }
        response.end(spec.body);
    };
    return Effect.acquireRelease(
        Effect.callback<{ readonly server: Server; readonly origin: string }, Cause.UnknownError>((resume) => {
            const server = createServer(handler);
            const onError = (error: Error) => resume(Effect.fail(new Cause.UnknownError(error, `Fixture server failed to bind ${host}: ${error.message}`)));
            server.once('error', onError);
            server.once('listening', () => {
                server.off('error', onError);
                const bound = server.address();
                if (bound === null || typeof bound === 'string') {
                    resume(Effect.fail(new Cause.UnknownError(bound, `Fixture server bound no TCP port on ${host}`)));
                    return;
                }
                resume(Effect.succeed({ server, origin: `http://${host}:${bound.port}` }));
            });
            server.listen(0, host);
        }),
        ({ server }) =>
            Effect.callback<void>((resume) => {
                server.closeAllConnections();
                server.close(() => resume(Effect.void));
            }),
    );
};

const acquire: Effect.Effect<FixtureEndpoints, Cause.UnknownError, Scope.Scope> = Effect.gen(function* () {
    const primaryOrigin = MutableRef.make('');
    const secondary = yield* listen('localhost', () => MutableRef.get(primaryOrigin));
    const primary = yield* listen('127.0.0.1', () => secondary.origin);
    MutableRef.set(primaryOrigin, primary.origin);
    return { origin: primary.origin, crossOrigin: secondary.origin, url: (path: string) => new URL(path, primary.origin).href, crossUrl: (path: string) => new URL(path, secondary.origin).href };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FixtureServer = {
    acquire,
    start: (): Promise<FixtureEndpoints & AsyncDisposable & { readonly close: () => Promise<void> }> =>
        Effect.gen(function* () {
            const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
            const scope = yield* Scope.make();
            const endpoints = yield* acquire.pipe(Scope.provide(scope));
            const close = () => runPromise(Scope.close(scope, Exit.void));
            return { ...endpoints, close, [Symbol.asyncDispose]: close };
        }).pipe(Effect.runPromise),
    test: Extension.test.extend<Record.ReadonlyRecord<never, never>, { readonly fixtures: FixtureEndpoints }>({
        fixtures: [({}, use) => Effect.flatMap(acquire, (endpoints) => Effect.promise(() => use(endpoints))).pipe(Effect.scoped, Effect.runPromise), { scope: 'worker' }],
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FixtureServer };
