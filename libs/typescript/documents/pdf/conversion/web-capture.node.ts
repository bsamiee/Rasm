import { Array, Context, Effect, Option, Record, Schema } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import type { Page } from 'playwright-core';
import type { Standard } from '#/conformance/standard';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Metadata } from '#/interchange/metadata';

// --- [VALUES] --------------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'chromium' } as const satisfies PdfError['reason'];
const NONCONFORMING = { _tag: 'Nonconforming', engine: 'chromium' } as const satisfies PdfError['reason'];

// --- [TYPES] ---------------------------------------------------------------------------

const Source = Schema.TaggedUnion({ Url: { url: Schema.URL }, Html: { html: Schema.String, base: Schema.Option(Schema.URL) }, Svg: { svg: Schema.String } });

class WebCapture extends Context.Service<WebCapture>()('@rasm/pdf/conversion/web-capture.node/WebCapture', {
    make: Effect.gen(function* () {
        const { chromium } = yield* Effect.tryPromise({ try: () => import('playwright-core'), catch: PdfError.from({ _tag: 'Unavailable' }, 'playwright-core') });
        const browser = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => chromium.launch(), catch: PdfError.from({ _tag: 'Unavailable' }, 'Chromium') }));
        return {
            print: Effect.fn('WebCapture.print')(
                function* (source: typeof Source.Type, { standard: _, ...options }: Omit<NonNullable<Parameters<Page['pdf']>[0]>, 'path' | 'tagged' | 'outline'> & { readonly standard?: Extract<Standard, 'ua1'> } = {}) {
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
                    return printed;
                },
                Effect.scoped,
                Effect.flatMap((bytes) => Document.open(bytes)),
                (printing, _, { standard } = {}) => Effect.tap(printing, (document) => (standard === undefined ? Effect.void : claimed(document, standard))),
            ),
        } as const;
    }),
}) {
    static readonly Source = Source;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const claimed = Effect.fnUntraced(function* (document: Document, standard: Standard) {
    const { info, language } = yield* Metadata.read(document);
    const absent = Record.keys(Record.filter({ 'document title': info.Title === undefined, 'document language': Option.isNone(language) }, (missing) => missing));
    yield* Array.isReadonlyArrayNonEmpty(absent) ? PdfError.of(NONCONFORMING, absent[0]) : Effect.void;
    yield* Metadata.write(document, { info, claims: [standard], displayTitle: true });
});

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

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebCapture };
