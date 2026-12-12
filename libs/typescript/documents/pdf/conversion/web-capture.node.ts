import { Context, Effect, Layer, Option, Schema, UndefinedOr } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import type { Page } from 'playwright-core';
import type { Standard } from '#/conformance/standard';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Metadata } from '#/interchange/metadata';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'chromium' } as const satisfies PdfError['reason'];
const NONCONFORMING = { _tag: 'Nonconforming', engine: 'chromium' } as const satisfies PdfError['reason'];

// --- [MODELS] --------------------------------------------------------------------------

const Source = Schema.TaggedUnion({
    Url: { url: Schema.URL },
    Html: { html: Schema.String, base: Schema.Option(Schema.URL) },
    Svg: { svg: Schema.String },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const navigate = (page: Page, url: string, subject: string) =>
    Effect.tryPromise({ try: (signal) => page.goto(url, { signal }), catch: PdfError.from({ _tag: 'Unavailable' }, subject) }).pipe(
        Effect.flatMap((response) =>
            Option.fromNullOr(response).pipe(
                Option.filter((answered) => !answered.ok()),
                Option.map((refused) => Effect.fail(PdfError.of(HttpClient.isTransientResponse(HttpClientResponse.fromWeb(HttpClientRequest.get(url), new Response(null, { status: refused.status() }))) ? { _tag: 'Unavailable' } : { _tag: 'Missing' }, subject, refused.statusText()))),
                Effect.transposeOption,
            ),
        ),
    );

// --- [SERVICES] ------------------------------------------------------------------------

class WebCapture extends Context.Service<WebCapture, { readonly print: (source: typeof Source.Type, options?: Omit<NonNullable<Parameters<Page['pdf']>[0]>, 'path' | 'tagged' | 'outline'> & { readonly standard?: Extract<Standard, 'ua1'> }) => Effect.Effect<Uint8Array, PdfError> }>()(
    '@rasm/pdf/conversion/web-capture.node/WebCapture',
) {
    static readonly Source = Source;

    static readonly layerChromium = Layer.effect(
        WebCapture,
        Effect.gen(function* () {
            const { chromium } = yield* Effect.tryPromise({ try: () => import('playwright-core'), catch: PdfError.from({ _tag: 'Unavailable' }, 'playwright-core') });
            const browser = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => chromium.launch(), catch: PdfError.from({ _tag: 'Unavailable' }, 'Chromium') }));
            return {
                print: Effect.fn('WebCapture.print')(function* (source, { standard, ...options } = {}) {
                    const page = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => browser.newPage(), catch: PdfError.from(ENGINE, 'page') }));
                    yield* Source.match(source, {
                        Url: ({ url }) => navigate(page, url.href, url.href),
                        Html: ({ html, base }) =>
                            Option.match(base, {
                                onNone: () => Effect.tryPromise({ try: (signal) => page.setContent(html, { signal }), catch: PdfError.from(ENGINE, 'HTML source') }),
                                onSome: (url) =>
                                    Effect.tryPromise({
                                        try: () =>
                                            page.route(
                                                (requested) => requested.href === url.href,
                                                (route) => route.fulfill({ contentType: 'text/html; charset=utf-8', body: html }),
                                                { times: 1 },
                                            ),
                                        catch: PdfError.from(ENGINE, url.href),
                                    }).pipe(Effect.andThen(navigate(page, url.href, url.href))),
                            }),
                        Svg: ({ svg }) => navigate(page, `data:image/svg+xml,${encodeURIComponent(svg)}`, 'SVG source'),
                    });
                    const printed = yield* Effect.tryPromise({ try: () => page.pdf({ ...options, tagged: true, outline: true }), catch: PdfError.from(ENGINE, 'print') }).pipe(Effect.map((buffer) => new Uint8Array(buffer)));
                    return yield* UndefinedOr.match(standard, {
                        onUndefined: () => Effect.succeed(printed),
                        onDefined: Effect.fnUntraced(function* (claimed) {
                            const document = yield* Document.open(printed);
                            const { info, language } = yield* Metadata.read(document);
                            if (info.Title === undefined) {
                                return yield* PdfError.of(NONCONFORMING, 'document title');
                            }
                            if (Option.isNone(language)) {
                                return yield* PdfError.of(NONCONFORMING, 'document language');
                            }
                            yield* Metadata.write(document, { info, claims: [claimed], displayTitle: true });
                            return yield* Document.save(document);
                        }, Effect.scoped),
                    });
                }, Effect.scoped),
            };
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebCapture };
