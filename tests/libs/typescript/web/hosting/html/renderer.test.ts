import { assert, it } from '@effect/vitest';
import { CacheControl } from '@rasm/http/message/cache-control';
import { ContentSecurityPolicy } from '@rasm/http/policy/content-security';
import { ResponsePolicy } from '@rasm/http/policy/response';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { HostingError } from '@rasm/web-hosting/errors';
import { HtmlRenderer } from '@rasm/web-hosting/html/renderer';
import { htmlRoutes } from '@rasm/web-hosting/html/routes';
import { Array, Deferred, Duration, Effect, Layer, Number, Logger, Option, pipe, Record, Ref, Schema, String, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Cookies, HttpRouter, HttpServerResponse } from 'effect/http';
import { AsyncResult } from 'effect/reactivity';
import { Head, Query, Route } from 'effect/ui';
import { Html, HtmlHead, HtmlHydrate } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const NONCE_PLACEHOLDER = '__CSP_NONCE__';
const SHELL = `<!DOCTYPE html><html><head><meta charset="utf-8"><link rel="icon" href="/favicon.ico"><script type="module" src="/assets/main-4f2a.js" nonce="${NONCE_PLACEHOLDER}"></script></head><body><div id="app"><!--app-html--></div></body></html>`;

class DrawingsProps extends Schema.Opaque<DrawingsProps>()(Schema.Struct({ title: Schema.String, sheet: Schema.String })) {}

const DrawingsPage = Html.component({ name: 'DrawingsPage', props: DrawingsProps, model: Schema.Struct({}), message: Schema.Never }).make({
    init: () => ({}),
    update: ($) => $.model,
    head: ($) => [Head.title($.props.title), HtmlHead.lang('fa'), HtmlHead.meta({ name: 'description', content: 'Sections and plans' }), HtmlHead.style('.sheet{margin:0}')],
    view: (h) => h.main(h.h1(h.props.title), h.p(h.props.sheet)),
});

class CountRooms extends Query.Service<CountRooms>()('test/CountRooms', { success: Schema.String, staleTime: '1 minute' }) {}

const SchedulePage = Html.component({ name: 'SchedulePage', model: Schema.Struct({}), message: Schema.Never, queries: { rooms: { query: CountRooms, args: () => ({}) } } }).make({
    init: () => ({}),
    update: ($) => $.model,
    view: (h) => h.p(AsyncResult.match(h.queries.rooms, { onInitial: () => 'Counting rooms', onFailure: () => 'Unknown', onSuccess: ({ value }) => value })),
});

const SiteRoute = Route.union({ Home: Route.make('/'), Plan: Route.make('/plan', { search: { level: Schema.optionalKey(Schema.FiniteFromString) } }), NotFound: Route.make('/*') });

const SitePage = Html.component({ name: 'SitePage', props: Schema.Struct({ route: SiteRoute }), model: Schema.Struct({}), message: Schema.Never }).make({
    init: () => ({}),
    update: ($) => $.model,
    view: (h) => h.h1(SiteRoute.match(h.props.route, { Home: () => 'Drawings', Plan: ({ search: { level } }) => `Level ${level}`, NotFound: () => 'Page not found' })),
});

const BrokenSheet = Html.component({ name: 'BrokenSheet', model: Schema.Struct({}), message: Schema.Never }).make({ init: () => ({}), update: ($) => $.model, view: () => assert.fail('Lost its sheet') });

const BrokenPage = Html.component({ name: 'BrokenPage', props: Schema.Struct({ broken: Schema.Literals(['child', 'root']) }), model: Schema.Struct({}), message: Schema.Never }).make({
    init: () => ({}),
    update: ($) => $.model,
    view: (h) => (h.props.broken === 'root' ? assert.fail('Lost its page') : h.main(BrokenSheet(h, { key: 'sheet', props: {} }))),
});

const renderer = (options?: Parameters<typeof HtmlRenderer.make>[1]) => HtmlRenderer.layer(() => Effect.succeed(SHELL), { noncePlaceholder: NONCE_PLACEHOLDER, ...options }).pipe(Layer.merge(SecureRandom.layerWebCrypto));

const renderPage = Effect.fn('renderPage')(
    function* (props: DrawingsProps, options: Parameters<typeof HtmlRenderer.render>[2] = {}) {
        const response = HttpServerResponse.toWeb(yield* HtmlRenderer.render(DrawingsPage, props, options));
        return { headers: response.headers, html: yield* Effect.promise(() => response.text()) };
    },
    Effect.scoped,
    Effect.provide(renderer()),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'renders valid HTML with escaped title text and preserves that text in hydration state',
    Effect.fnUntraced(function* () {
        const input = { title: '</script><script>alert(1)</script>', sheet: 'Sheet A-101' };
        const { headers, html } = yield* renderPage(input);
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
        const state = yield* Effect.fromNullishOr(/<script type="application\/json" id="state"[^>]*>(?<json>[\s\S]*?)<\/script>/v.exec(html)?.groups?.['json']).pipe(Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)))));
        assert.deepStrictEqual(yield* HtmlHydrate.decodeProps(DrawingsPage, state), input);
        assert.notInclude(html, '<script>alert(1)');
    }),
);

it.effect(
    'applies script nonce and style-src-elem nonce while preserving style-src-attr unsafe-inline and preventing placeholder exfiltration',
    Effect.fnUntraced(function* () {
        const adversarial = { title: `Sheet ${NONCE_PLACEHOLDER}`, sheet: `User text ${NONCE_PLACEHOLDER}` };
        const { headers, html } = yield* renderPage(adversarial, {
            responses: ResponsePolicy.make({ contentSecurityPolicy: ContentSecurityPolicy.merge({ 'script-src': ["'self'"], 'style-src': ["'self'"], 'style-src-attr': ["'unsafe-inline'"], 'connect-src': ["'self'"] }, { 'connect-src': ['https://bucket.example'] }), nonceStyles: true }),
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
        const { headers, html } = yield* renderPage({ title: 'Drawings', sheet: 'Sheet A-101' });
        assert.isNull(headers.get('content-security-policy'));
        assert.notInclude(html, NONCE_PLACEHOLDER);
    }),
);

it.effect(
    'reads a failed template again, then serves the first good one from its cache, or each new one where caching is off',
    Effect.fnUntraced(function* () {
        const revisions = [undefined, 'first', 'second', 'third'].values();
        const read = (path: string) => Effect.suspend(() => UndefinedOr.match(revisions.next().value, { onUndefined: () => HostingError.of({ _tag: 'Unavailable', status: 503 }, path), onDefined: (revision) => Effect.succeed(SHELL.replace('</body>', `${revision} revision</body>`)) }));
        const [cached, uncached] = yield* Effect.all([HtmlRenderer.make(read), HtmlRenderer.make(read, { cache: false })]);
        const readRevision = ({ template }: typeof cached) => Effect.map(template('/plans/'), (fill) => /(?:first|second|third) revision/v.exec(fill({ html: '', state: {}, model: undefined, failures: [], head: '', htmlAttributes: '', bodyAttributes: '' }, ''))?.[0]);
        assert.deepStrictEqual((yield* Effect.flip(cached.template('/plans/'))).reason, { _tag: 'Unavailable', status: 503 });
        assert.deepStrictEqual(yield* Effect.all([readRevision(cached), readRevision(cached), readRevision(uncached), readRevision(uncached)]), ['first revision', 'first revision', 'second revision', 'third revision']);
    }),
);

it.effect(
    'reads each template once, however many a site has',
    Effect.fnUntraced(function* () {
        const reads = yield* Ref.make(0);
        const { template } = yield* HtmlRenderer.make(() => Effect.as(Ref.update(reads, Number.increment), SHELL));
        const paths = Array.makeBy(100, (sheet) => `/sheets/${sheet}/`);
        yield* Effect.forEach([...paths, ...paths], (path) => template(path));
        assert.strictEqual(yield* Ref.get(reads), paths.length);
    }),
);

it.effect(
    'sends a page at its budget and the result of a slower query after it in the same response, or alone once no deadline is stated',
    Effect.fnUntraced(function* () {
        const revealed = yield* Deferred.make<string>();
        const services = yield* Layer.build(CountRooms.toLayer(() => Deferred.await(revealed)).pipe(Layer.merge(renderer())));
        const page = (options?: Pick<NonNullable<Parameters<typeof HtmlRenderer.render>[2]>, 'deadline'>) => HtmlRenderer.render(SchedulePage, {}, { budget: 0, ...options }).pipe(Effect.provideContext(services), Effect.map(HttpServerResponse.toWeb));
        const streamed = yield* page({ deadline: '1 minute' });
        const whole = yield* Effect.flatMap(page(), (response) => Effect.promise(() => response.text()));
        const parts = yield* Effect.fromNullishOr(streamed.body).pipe(Effect.map((body) => body.pipeThrough(new TextDecoderStream()).getReader()));
        const { value = '' } = yield* Effect.promise(() => parts.read());
        yield* Deferred.succeed(revealed, '12 rooms');
        const { value: rest = '' } = yield* Effect.promise(() => parts.read());
        assert.deepStrictEqual([value.includes('Counting rooms'), value.includes('12 rooms'), rest.includes('12 rooms'), whole.includes('Counting rooms'), whole.includes('</html>')], [true, false, true, true, true]);
    }, Effect.scoped),
);

it.effect(
    'serves a routed app under one nonce per response, with 404 for its catch-all route',
    Effect.fnUntraced(function* () {
        const pages = htmlRoutes(SiteRoute, (route, options) => HtmlRenderer.render(SitePage, { route }, { ...options, responses: ResponsePolicy.make({ contentSecurityPolicy: { 'script-src': ["'self'"] } }) })).pipe(HttpRouter.provideRequest(renderer()));
        const { handler } = yield* Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(pages, { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        );
        const answers = yield* Effect.forEach(['/', '/plans'], (path) =>
            Effect.promise(async () => {
                const response = await handler(new Request(`https://drawing.example${path}`));
                return { status: response.status, html: await response.text(), nonce: /'nonce-(?<nonce>[^']+)'/v.exec(response.headers.get('content-security-policy') ?? '')?.groups?.['nonce'] ?? 'absent' };
            }),
        );
        assert.deepStrictEqual(
            answers.map(({ status, html, nonce }) => ({ status, scripts: html.split(`nonce="${nonce}"`).length - 1, placeholderLeft: html.includes(NONCE_PLACEHOLDER) })),
            [
                { status: 200, scripts: 2, placeholderLeft: false },
                { status: 404, scripts: 2, placeholderLeft: false },
            ],
        );
        assert.strictEqual(new Set(answers.map(({ nonce }) => nonce)).size, 2);
    }, Effect.scoped),
);

it.effect(
    'sends a reader on from an address that moved or holds a value no route reads, keeping the rest of its search',
    Effect.fnUntraced(function* () {
        const pages = htmlRoutes(SiteRoute, (route, options) => HtmlRenderer.render(SitePage, { route }, options)).pipe(HttpRouter.provideRequest(renderer()));
        const { handler } = yield* Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(pages, { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        );
        const answers = yield* Effect.forEach(['/plan?level=2&utm_source=mail', '/plan/', '/plan?level=attic&utm_source=mail'], (path) => Effect.promise(() => handler(new Request(`https://drawing.example${path}`)).then(({ status, headers }) => ({ status, location: headers.get('location') }))));
        assert.deepStrictEqual(answers, [
            { status: 200, location: null },
            { status: 301, location: '/plan' },
            { status: 302, location: '/plan?utm_source=mail' },
        ]);
    }, Effect.scoped),
);

it.effect.each([
    { broken: 'child', status: 200 },
    { broken: 'root', status: 500 },
] as const)(
    'answers $status for a page whose $broken fails, and lets no cache keep it',
    Effect.fnUntraced(function* ({ broken, status }) {
        const response = yield* HtmlRenderer.render(BrokenPage, { broken }, { cacheTags: ['drawings'], headers: { 'Cache-Control': 'public, max-age=60' } }).pipe(Effect.provide(Layer.merge(renderer({ cacheControl: CacheControl.make({ public: true, 'max-age': Duration.minutes(2) }) }), Logger.layer([]))));
        assert.deepStrictEqual({ status: response.status, cache: response.headers['cache-control'], tag: response.headers['cache-tag'] }, { status, cache: 'private, no-store', tag: undefined });
    }),
);

it.effect(
    'emits document status, cache tags, cache policy and cookies with a caller cache override',
    Effect.fnUntraced(function* () {
        const props: DrawingsProps = { title: 'Drawings', sheet: 'A-103' };
        const options = { status: 202, cacheTags: ['drawing-3', 'plans'], cookies: Cookies.setUnsafe(Cookies.empty, 'layout', 'grid', { path: '/' }) };
        const services = yield* Layer.build(renderer({ cacheControl: CacheControl.make({ public: true, 'max-age': Duration.minutes(2) }) }));
        const normalResponse = yield* HtmlRenderer.render(DrawingsPage, props, options).pipe(Effect.provideContext(services));
        const overriddenResponse = yield* HtmlRenderer.render(DrawingsPage, props, { ...options, cacheTags: [], headers: { 'Cache-Control': 'no-store' } }).pipe(Effect.provideContext(services));
        const normal = HttpServerResponse.toWeb(normalResponse);
        const overridden = HttpServerResponse.toWeb(overriddenResponse);
        assert.strictEqual(normal.status, 202);
        assert.strictEqual(normal.headers.get('cache-control'), 'public, max-age=120');
        assert.strictEqual(normal.headers.get('cache-tag'), 'drawing-3,plans');
        assert.include(normal.headers.getSetCookie(), 'layout=grid; Path=/');
        assert.strictEqual(overridden.headers.get('cache-control'), 'no-store');
        assert.isNull(overridden.headers.get('cache-tag'));
    }, Effect.scoped),
);
