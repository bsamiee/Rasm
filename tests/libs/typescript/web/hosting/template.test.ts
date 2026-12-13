import { assert, it } from '@effect/vitest';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { assertValidHtml } from '@rasm/testing/web/html';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Array, Duration, Effect, FileSystem, Layer, Option, Path, pipe, PlatformError, Record, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Cookies, HttpEffect, HttpServerResponse } from 'effect/http';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlHydrate } from 'effect/ui/html';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NONCE_PLACEHOLDER = '__CSP_NONCE__';
const SHELL = `<!DOCTYPE html><html><head><meta charset="utf-8"><link rel="icon" href="/favicon.ico"><script type="module" src="/assets/main-4f2a.js" nonce="${NONCE_PLACEHOLDER}"></script></head><body><div id="app"><!--app-html--></div></body></html>`;

// --- [MODELS] --------------------------------------------------------------------------

class DrawingsProps extends Schema.Opaque<DrawingsProps>()(
    Schema.Struct({
        title: Schema.String,
        sheet: Schema.String,
    }),
) {}

const DrawingsPage = Html.component({
    name: 'DrawingsPage',
    props: DrawingsProps,
    model: Schema.Struct({}),
    message: Schema.Never,
}).make({
    init: () => ({}),
    update: ($) => $.model,
    head: ($) => [Head.title($.props.title), HtmlHead.lang('fa'), HtmlHead.meta({ name: 'description', content: 'Sections and plans' }), HtmlHead.style('.sheet{margin:0}')],
    view: (h) => h.main(h.h1(h.props.title), h.p(h.props.sheet)),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderPage = Effect.fn('renderPage')(
    function* (props: DrawingsProps, options: Parameters<typeof Renderer.render>[2] = {}) {
        const response = HttpServerResponse.toWeb(
            yield* Renderer.render(DrawingsPage, props, {
                includeProps: true,
                noncePlaceholder: NONCE_PLACEHOLDER,
                ...options,
            }),
        );
        return { headers: response.headers, html: yield* Effect.promise(() => response.text()) };
    },
    Effect.provide([Layer.effect(Renderer, Renderer.make({ fetch: HttpEffect.toWebHandler(Effect.succeed(HttpServerResponse.html(SHELL))) })), SecureRandom.layerWebCrypto]),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'renders a valid HTML document with template tags, head metadata, and escaped title',
    Effect.fnUntraced(function* () {
        const { headers, html } = yield* renderPage({ title: '</script><script>alert(1)</script>', sheet: 'Sheet A-101' });
        const head = html.slice(html.indexOf('<head>'), html.indexOf('</head>'));
        yield* assertValidHtml(html);
        assert.deepStrictEqual(
            {
                type: headers.get('content-type'),
                language: /^<!doctype html><html lang="fa"[^>]*>/iu.test(html),
                icon: head.includes('<link rel="icon" href="/favicon.ico">'),
                titles: html.match(/<title[^>]*>/gu)?.length ?? 0,
                title: /<title[^>]*>&lt;\/script&gt;&lt;script&gt;alert\(1\)&lt;\/script&gt;<\/title>/u.test(head),
                description: /<meta name="description" content="Sections and plans"[^>]*>/u.test(head),
                body: html.includes('Sheet A-101'),
                placeholderLeft: html.includes(NONCE_PLACEHOLDER),
            },
            { type: 'text/html; charset=utf-8', language: true, icon: true, titles: 1, title: true, description: true, body: true, placeholderLeft: false },
        );
    }),
);

it.effect(
    'serializes state safely so no payload breaks out of script and HtmlHydrate.decodeProps recovers props',
    Effect.fnUntraced(function* () {
        const input = { title: '</script><script>alert(1)</script>', sheet: 'Sheet A-101' };
        const { html } = yield* renderPage(input);
        const match = /<script type="application\/json" id="state"[^>]*>(?<json>[\s\S]*?)<\/script>/u.exec(html);
        const rawJson = yield* Effect.fromNullishOr(match?.groups?.['json']);
        const state = yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)))(rawJson);
        const decoded = yield* HtmlHydrate.decodeProps(DrawingsPage, state);
        assert.deepStrictEqual({ injected: html.split('<script>alert(1)').length - 1, decoded }, { injected: 0, decoded: input });
    }),
);

it.effect(
    'applies script nonce and style-src-elem nonce while preserving style-src-attr unsafe-inline and preventing placeholder exfiltration',
    Effect.fnUntraced(function* () {
        const adversarial = { title: `Sheet ${NONCE_PLACEHOLDER}`, sheet: `User text ${NONCE_PLACEHOLDER}` };
        const { headers, html } = yield* renderPage(adversarial, {
            responses: ResponsePolicy.make({ contentSecurity: ResponsePolicy.mergeContentSecurity({ 'script-src': ["'self'"], 'style-src': ["'self'"], 'style-src-attr': ["'unsafe-inline'"], 'connect-src': ["'self'"] }, { 'connect-src': ['https://bucket.example'] }), nonceStyles: true }),
        });
        const policy = yield* Effect.fromNullishOr(headers.get('content-security-policy'));
        const nonce = yield* String.match(/'nonce-(?<nonce>[^']+)'/u)(policy).pipe(Option.flatMap(Array.get(1)), Effect.fromOption);
        const directives = pipe(
            String.split(policy, ';'),
            Array.map((directive) => String.split(String.trim(directive), /\s+/u)),
            Array.map(([name, ...sources]) => [name, new Set(sources)] as const),
            Record.fromEntries,
        );
        const moduleScriptHasNonce = new RegExp(`<script type="module" src="/assets/main-4f2a\\.js" nonce="${RegExp.escape(nonce)}">`, 'u').test(html);
        const headStyleHasNonce = new RegExp(`<style[^>]*nonce="${RegExp.escape(nonce)}"[^>]*>`, 'u').test(html);
        const stateScriptHasNonce = new RegExp(`<script type="application/json" id="state" nonce="${RegExp.escape(nonce)}">`, 'u').test(html);
        assert.deepStrictEqual(
            {
                directives,
                moduleScriptHasNonce,
                headStyleHasNonce,
                stateScriptHasNonce,
                userTextUntouched: html.includes(`<p>User text ${NONCE_PLACEHOLDER}</p>`),
            },
            {
                directives: {
                    'script-src': new Set(["'self'", `'nonce-${nonce}'`]),
                    'style-src': new Set(["'self'"]),
                    'style-src-elem': new Set(["'self'", `'nonce-${nonce}'`]),
                    'style-src-attr': new Set(["'unsafe-inline'"]),
                    'connect-src': new Set(["'self'", 'https://bucket.example']),
                },
                moduleScriptHasNonce: true,
                headStyleHasNonce: true,
                stateScriptHasNonce: true,
                userTextUntouched: true,
            },
        );
    }),
);

it.effect(
    'sets no content security policy for a page stating none',
    Effect.fnUntraced(function* () {
        const { headers } = yield* renderPage({ title: 'Drawings', sheet: 'Sheet A-101' });
        assert.isFalse(headers.has('content-security-policy'));
    }),
);

it.effect(
    'cancels unavailable asset bodies and retries failed shell reads while caching successful reads',
    Effect.fnUntraced(function* () {
        const cancel = vi.fn<() => void>();
        const fetch = vi
            .fn<(request: Request) => Promise<Response>>()
            .mockResolvedValueOnce(new Response(new ReadableStream<Uint8Array>({ cancel }), { status: 503 }))
            .mockResolvedValueOnce(new Response(SHELL));
        yield* Effect.gen(function* () {
            const renderer = yield* Renderer;
            const failure = yield* Effect.flip(renderer.shell('/plans/'));
            assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject }, { reason: { _tag: 'Unavailable', status: 503 }, subject: '/plans/' });
            assert.strictEqual(cancel.mock.calls.length, 1);
            assert.strictEqual(yield* renderer.shell('/plans/'), SHELL);
            assert.strictEqual(yield* renderer.shell('/plans/'), SHELL);
            assert.deepStrictEqual(
                fetch.mock.calls.map(([request]) => request.url),
                ['http://localhost/plans/', 'http://localhost/plans/'],
            );
        }).pipe(Effect.provideServiceEffect(Renderer, Renderer.make({ fetch })));
    }),
);

it.effect(
    'reads a fresh shell each time when caching is disabled',
    Effect.fnUntraced(function* () {
        const fetch = vi.fn<(request: Request) => Promise<Response>>().mockResolvedValueOnce(new Response('first revision')).mockResolvedValueOnce(new Response('second revision'));
        yield* Effect.gen(function* () {
            const renderer = yield* Renderer;
            assert.strictEqual(yield* renderer.shell('/plans/'), 'first revision');
            assert.strictEqual(yield* renderer.shell('/plans/'), 'second revision');
        }).pipe(Effect.provideServiceEffect(Renderer, Renderer.make({ fetch }, { cache: false })));
    }),
);

it.effect.each([
    { template: '/', file: '/shell/index.html' },
    { template: '/plans/', file: '/shell/plans/index.html' },
    { template: '/sheet.html', file: '/shell/sheet.html' },
])(
    'resolves a $template shell to $file',
    Effect.fnUntraced(function* ({ template, file }) {
        const renderer = yield* Path.Path.pipe(
            Effect.flatMap((path) => Renderer.make({ root: '/shell', path, fileSystem: FileSystem.makeNoop({ readFileString: (requested) => (requested === file ? Effect.succeed(SHELL) : Effect.die(`Unexpected shell path: ${requested}`)) }) })),
            Effect.provide(Path.layer),
        );
        const shell = yield* renderer.shell(template);
        assert.strictEqual(shell, SHELL);
    }),
);

it.effect(
    'reports a missing template as unavailable at its requested route',
    Effect.fnUntraced(function* () {
        const renderer = yield* Path.Path.pipe(
            Effect.flatMap((path) => Renderer.make({ root: '/shell', path, fileSystem: FileSystem.makeNoop({ readFileString: (requested) => Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'readFileString', pathOrDescriptor: requested })) }) })),
            Effect.provide(Path.layer),
        );
        const failure = yield* Effect.flip(renderer.shell('/missing.html'));
        assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Unavailable', subject: '/missing.html' });
    }),
);

it.effect(
    'emits document status, cache tags, cache policy and cookies with a caller cache override',
    Effect.fnUntraced(function* () {
        const props: DrawingsProps = { title: 'Drawings', sheet: 'A-103' };
        const options = { status: 202, tags: ['drawing-3', 'plans'], cookies: Cookies.setUnsafe(Cookies.empty, 'layout', 'grid', { path: '/' }) };
        const renderer = Layer.effect(
            Renderer,
            Renderer.make(() => Effect.succeed(SHELL), { cacheControl: { public: true, 'max-age': Duration.minutes(2) } }),
        );
        const normalResponse = yield* Renderer.render(DrawingsPage, props, options).pipe(Effect.provide([renderer, SecureRandom.layerWebCrypto]));
        const overriddenResponse = yield* Renderer.render(DrawingsPage, props, { ...options, tags: [], headers: { 'Cache-Control': 'no-store' } }).pipe(Effect.provide([renderer, SecureRandom.layerWebCrypto]));
        const normal = HttpServerResponse.toWeb(normalResponse);
        const overridden = HttpServerResponse.toWeb(overriddenResponse);
        assert.strictEqual(normal.status, 202);
        assert.strictEqual(normal.headers.get('cache-control'), 'public, max-age=120');
        assert.strictEqual(normal.headers.get('cache-tag'), 'drawing-3,plans');
        assert.include(normal.headers.getSetCookie(), 'layout=grid; Path=/');
        assert.strictEqual(overridden.headers.get('cache-control'), 'no-store');
        assert.isNull(overridden.headers.get('cache-tag'));
    }),
);
