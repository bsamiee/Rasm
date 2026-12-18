import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Array, Duration, Effect, FileSystem, Layer, Option, Path, pipe, Record, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Cookies, HttpEffect, HttpServerResponse } from 'effect/http';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlHydrate } from 'effect/ui/html';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NONCE_PLACEHOLDER = '__CSP_NONCE__';
const SHELL = `<!DOCTYPE html><html><head><meta charset="utf-8"><link rel="icon" href="/favicon.ico"><script type="module" src="/assets/main-4f2a.js" nonce="${NONCE_PLACEHOLDER}"></script></head><body><div id="app"><!--app-html--></div></body></html>`;

// --- [MODELS] --------------------------------------------------------------------------

class DrawingsProps extends Schema.Opaque<DrawingsProps>()(Schema.Struct({ title: Schema.String, sheet: Schema.String })) {}

const DrawingsPage = Html.component({ name: 'DrawingsPage', props: DrawingsProps, model: Schema.Struct({}), message: Schema.Never }).make({
    init: () => ({}),
    update: ($) => $.model,
    head: ($) => [Head.title($.props.title), HtmlHead.lang('fa'), HtmlHead.meta({ name: 'description', content: 'Sections and plans' }), HtmlHead.style('.sheet{margin:0}')],
    view: (h) => h.main(h.h1(h.props.title), h.p(h.props.sheet)),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderPage = Effect.fn('renderPage')(
    function* (props: DrawingsProps, options: Parameters<typeof Renderer.render>[2] = {}) {
        const response = HttpServerResponse.toWeb(yield* Renderer.render(DrawingsPage, props, { includeProps: true, noncePlaceholder: NONCE_PLACEHOLDER, ...options }));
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
        yield* validateHtml(html);
        assert.deepStrictEqual(
            {
                type: headers.get('content-type'),
                language: /^<!doctype html><html lang="fa"[^>]*>/iv.test(html),
                icon: head.includes('<link rel="icon" href="/favicon.ico">'),
                titles: html.match(/<title[^>]*>/gv)?.length ?? 0,
                title: /<title[^>]*>&lt;\/script&gt;&lt;script&gt;alert\(1\)&lt;\/script&gt;<\/title>/v.test(head),
                description: /<meta name="description" content="Sections and plans"[^>]*>/v.test(head),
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
        const match = /<script type="application\/json" id="state"[^>]*>(?<json>[\s\S]*?)<\/script>/v.exec(html);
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
        const nonce = yield* String.match(/'nonce-(?<nonce>[^']+)'/v)(policy).pipe(Option.flatMap(Array.get(1)), Effect.fromOption);
        const directives = pipe(
            String.split(policy, ';'),
            Array.map((directive) => String.split(String.trim(directive), /\s+/v)),
            Array.map(([name, ...sources]) => [name, new Set(sources)] as const),
            Record.fromEntries,
        );
        const moduleScriptHasNonce = new RegExp(`<script type="module" src="/assets/main-4f2a\\.js" nonce="${RegExp.escape(nonce)}">`, 'u').test(html);
        const headStyleHasNonce = new RegExp(`<style[^>]*nonce="${RegExp.escape(nonce)}"[^>]*>`, 'u').test(html);
        const stateScriptHasNonce = new RegExp(`<script type="application/json" id="state" nonce="${RegExp.escape(nonce)}">`, 'u').test(html);
        assert.deepStrictEqual(
            { directives, moduleScriptHasNonce, headStyleHasNonce, stateScriptHasNonce, userTextUntouched: html.includes(`<p>User text ${NONCE_PLACEHOLDER}</p>`) },
            {
                directives: { 'script-src': new Set(["'self'", `'nonce-${nonce}'`]), 'style-src': new Set(["'self'"]), 'style-src-elem': new Set(["'self'", `'nonce-${nonce}'`]), 'style-src-attr': new Set(["'unsafe-inline'"]), 'connect-src': new Set(["'self'", 'https://bucket.example']) },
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
    'cancels the body of an unavailable shell, retries it, and serves the first good shell from cache after the peer changes it',
    Effect.fnUntraced(function* () {
        const cancelled = Promise.withResolvers<void>();
        const answers = [new Response(new ReadableStream<Uint8Array>({ cancel: () => cancelled.resolve() }), { status: 503 }), new Response('first revision'), new Response('second revision')].values();
        const renderer = yield* Renderer.make({ fetch: (request) => Promise.resolve(request.url === 'http://localhost/plans/' ? (answers.next().value ?? new Response(null, { status: 410 })) : new Response(null, { status: 404 })) });
        const failure = yield* Effect.flip(renderer.shell('/plans/'));
        yield* Effect.promise(() => cancelled.promise);
        const shells = yield* Effect.all([renderer.shell('/plans/'), renderer.shell('/plans/')]);

        assert.deepStrictEqual({ reason: failure.reason, subject: failure.subject, shells }, { reason: { _tag: 'Unavailable', status: 503 }, subject: '/plans/', shells: ['first revision', 'first revision'] });
    }),
);

it.effect(
    'reads a fresh shell each time when caching is disabled',
    Effect.fnUntraced(function* () {
        const answers = [new Response('first revision'), new Response('second revision')].values();
        const renderer = yield* Renderer.make({ fetch: () => Promise.resolve(answers.next().value ?? new Response(null, { status: 410 })) }, { cache: false });

        assert.deepStrictEqual(yield* Effect.all([renderer.shell('/plans/'), renderer.shell('/plans/')]), ['first revision', 'second revision']);
    }),
);

it.layer(layer)('shells read from a folder', (methods) => {
    methods.effect.each([
        { template: '/', shell: 'root index' },
        { template: '/plans/', shell: 'plans index' },
        { template: '/sheet.html', shell: 'sheet' },
    ])(
        'resolves $template to the file holding "$shell"',
        Effect.fnUntraced(function* ({ template, shell }) {
            const [root, path, fileSystem] = yield* Effect.all([temporaryFolder({ 'index.html': 'root index', 'plans/index.html': 'plans index', 'sheet.html': 'sheet' }), Path.Path, FileSystem.FileSystem]);
            const renderer = yield* Renderer.make({ root, path, fileSystem });

            assert.strictEqual(yield* renderer.shell(template), shell);
        }),
    );

    methods.effect.each(['/missing.html', '/../outside.html', '/plans/../../outside.html'])(
        'reports %s as unavailable at its requested route',
        Effect.fnUntraced(function* (template) {
            const [parent, path, fileSystem] = yield* Effect.all([temporaryFolder({ 'outside.html': 'outside', 'shell/index.html': 'root index' }), Path.Path, FileSystem.FileSystem]);
            const renderer = yield* Renderer.make({ root: path.join(parent, 'shell'), path, fileSystem });
            const failure = yield* Effect.flip(renderer.shell(template));

            assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Unavailable', subject: template });
        }),
    );
});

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
