import { assert, it } from '@effect/vitest';
import { Renderer } from '@rasm/web-hosting/html/renderer';
import { Security } from '@rasm/web-hosting/http/security';
import { HtmlValidation } from '@rasm/web-ui/testing/html-validate';
import { Array, Effect, Option, pipe, Record, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpEffect, HttpServerResponse } from 'effect/http';
import { Head } from 'effect/ui';
import { Html, HtmlHead, HtmlHydrate } from 'effect/ui/html';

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
    Effect.provide([Renderer.fromFetcher({ fetch: HttpEffect.toWebHandler(Effect.succeed(HttpServerResponse.html(SHELL))) }), SecureRandom.layerWebCrypto]),
);

const parseCsp = (policy: string) =>
    pipe(
        String.split(policy, ';'),
        Array.map((directive) => String.split(String.trim(directive), /\s+/u)),
        Array.map(([name, ...sources]) => [name, new Set(sources)] as const),
        Record.fromEntries,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'renders a valid HTML document with template tags, head metadata, and escaped title',
    Effect.fnUntraced(function* () {
        const { headers, html } = yield* renderPage({ title: '</script><script>alert(1)</script>', sheet: 'Sheet A-101' });
        const head = html.slice(html.indexOf('<head>'), html.indexOf('</head>'));
        yield* HtmlValidation.assertValid(html);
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
            csp: Security.csp.merge({ 'script-src': ["'self'"], 'style-src': ["'self'"], 'style-src-attr': ["'unsafe-inline'"], 'connect-src': ["'self'"] }, { 'connect-src': ['https://bucket.example'] }),
            styleNonce: true,
        });
        const policy = yield* Effect.fromNullishOr(headers.get('content-security-policy'));
        const nonce = yield* String.match(/'nonce-(?<nonce>[^']+)'/u)(policy).pipe(Option.flatMap(Array.get(1)), Effect.fromOption);
        const directives = parseCsp(policy);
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
