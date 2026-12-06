import { assert, it } from '@effect/vitest';
import { Security } from '@rasm/web-hosting/http/security';
import { Page } from '@rasm/web-hosting/react/page';
import { Renderer } from '@rasm/web-hosting/react/renderer';
import { Array, Cause, Deferred, Effect, Function, Option, pipe, Predicate, Record, Schema, Sink, Stream, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpEffect, HttpServerResponse } from 'effect/http';
import { createElement, Suspense, use } from 'react';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Sheet = ({ drawn }: { readonly drawn: Promise<string> }) => createElement('p', null, use(drawn));
const renderPage = Effect.fn('renderPage')(
    function* (drawn: Effect.Effect<string>, policy?: Parameters<typeof Security.csp.serialize>[0]) {
        const sheet = Effect.runPromiseWith(yield* Effect.context<never>())(drawn);
        const page = new Page({
            name: 'drawings',
            schema: Schema.String,
            render: (title) => createElement('main', null, createElement('title', null, title), createElement('meta', { name: 'description', content: 'Sections and plans' }), createElement(Suspense, { fallback: 'Drawing sheet' }, createElement(Sheet, { drawn: sheet }))),
        });
        const response = HttpServerResponse.toWeb(yield* Renderer.render(page, '</script><script>alert(1)</script>', policy === undefined ? {} : { csp: Security.csp.merge(policy, { 'connect-src': ['https://bucket.example'] }) }));
        const body = yield* Effect.fromNullishOr(response.body);
        return { page, headers: response.headers, text: Stream.fromReadableStream({ evaluate: () => body.pipeThrough(new TextDecoderStream()), onError: (error) => new Cause.UnknownError(error, 'response body read') }) };
    },
    Effect.provide([
        Renderer.fromFetcher({ fetch: HttpEffect.toWebHandler(Effect.succeed(HttpServerResponse.html('<!doctype html><html lang="fa"><head><meta charset="UTF-8"><link rel="icon" href="/favicon.ico"><script type="module" src="/assets/main-4f2a.js"></script></head><body></body></html>'))) }),
        SecureRandom.layerWebCrypto,
    ]),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'sends the document head and the fallback of suspended content before that content settles, then the content',
    Effect.fnUntraced(function* () {
        const drawn = yield* Deferred.make<string>();
        const { text } = yield* drawn.pipe(Deferred.await, renderPage);
        const [shell, rest] = yield* Stream.peel(text, Sink.reduceWhile(Function.constant(''), Predicate.not(String.includes('Drawing sheet')), String.concat));
        assert.deepStrictEqual({ module: /<script\b(?=[^>]*\btype="module")(?=[^>]*\bsrc="\/assets\/main-4f2a\.js")[^>]*><\/script>/u.test(shell), fallback: shell.includes('Drawing sheet'), settled: shell.includes('Sheet A-101') }, { module: true, fallback: true, settled: false });
        yield* Deferred.succeed(drawn, 'Sheet A-101');
        assert.include(yield* Stream.mkString(rest), 'Sheet A-101');
    }),
);

it.effect(
    'renders one document in the template language whose head holds the template tags and the metadata the page states',
    Effect.fnUntraced(function* () {
        const { headers, text } = yield* renderPage(Effect.succeed('Sheet A-101'));
        const page = yield* Stream.mkString(text);
        const head = page.slice(page.indexOf('<head>'), page.indexOf('</head>'));
        assert.deepStrictEqual(
            {
                type: headers.get('content-type'),
                language: /^<!doctype html><html lang="fa">/iu.test(page),
                icon: head.includes('<link rel="icon" href="/favicon.ico">'),
                titles: page.split('<title>').length - 1,
                title: head.includes('<title>&lt;/script&gt;&lt;script&gt;alert(1)&lt;/script&gt;</title>'),
                description: /<meta name="description" content="Sections and plans"\/?>/u.test(head),
            },
            { type: 'text/html; charset=utf-8', language: true, icon: true, titles: 1, title: true, description: true },
        );
    }),
);

it.effect(
    'carries request data in a script no value closes, decoding to the value served',
    Effect.fnUntraced(function* () {
        const { page, text } = yield* renderPage(Effect.succeed('Sheet A-101'));
        const html = yield* Stream.mkString(text);
        const open = `<script id="${page.data.id}" type="application/json">`;
        const data = html.slice(html.indexOf(open) + open.length);
        const json = data.slice(0, data.indexOf('</script>'));
        assert.deepStrictEqual({ scripts: html.split('<script>alert(1)').length - 1, value: Schema.decodeOption(Schema.fromJsonString(Schema.Unknown))(json) }, { scripts: 0, value: Option.some('</script><script>alert(1)</script>') });
    }),
);

it.effect(
    'states the content security policy with the sources of the request and one nonce every inline script it sends holds',
    Effect.fnUntraced(function* () {
        const drawn = yield* Deferred.make<string>();
        const { headers, text } = yield* renderPage(Deferred.await(drawn), { 'script-src': ["'self'"], 'connect-src': ["'self'"] });
        const policy = yield* Effect.fromNullishOr(headers.get('content-security-policy'));
        const nonce = yield* String.match(/'nonce-(?<nonce>[^']+)'/u)(policy).pipe(Option.flatMap(Array.get(1)), Effect.fromOption);
        yield* Deferred.succeed(drawn, 'Sheet A-101');
        const held = Array.dedupe(
            (yield* Stream.mkString(text))
                .matchAll(/<script(?![^>]*(?:src=|application\/json))[^>]*>/gu)
                .map(([tag]) => tag.includes(`nonce="${nonce}"`))
                .toArray(),
        );
        const directives = pipe(
            String.split(policy, ';'),
            Array.map((directive) => String.split(String.trim(directive), /\s+/u)),
            Array.map(([name, ...sources]) => [name, new Set(sources)] as const),
            Record.fromEntries,
        );
        assert.deepStrictEqual({ directives, held }, { directives: { 'script-src': new Set(["'self'", `'nonce-${nonce}'`]), 'connect-src': new Set(["'self'", 'https://bucket.example']) }, held: [true] });
    }),
);

it.effect(
    'sets no content security policy for a page stating none',
    Effect.fnUntraced(function* () {
        const { headers } = yield* renderPage(Effect.succeed('Sheet A-101'));
        assert.isFalse(headers.has('content-security-policy'));
    }),
);
