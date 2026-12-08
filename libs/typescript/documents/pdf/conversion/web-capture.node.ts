import { Effect, Layer, Option } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import type { Page } from 'playwright-core';
import { WebCapture } from '#/conversion/web-capture';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Metadata } from '#/interchange/metadata';

// --- [TYPES] ---------------------------------------------------------------------------

type Print = WebCapture['Service']['print'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'chromium' } as const satisfies PdfError['reason'];
const NONCONFORMING = { _tag: 'Nonconforming', engine: 'chromium' } as const satisfies PdfError['reason'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const navigate = (page: Page, url: string, subject: string) =>
    Effect.tryPromise({ try: (signal) => page.goto(url, { signal }), catch: PdfError.of({ _tag: 'Unavailable' }, subject) }).pipe(
        Effect.flatMap((response) =>
            Option.fromNullOr(response).pipe(
                Option.filter((answered) => !answered.ok()),
                Option.map((refused) => PdfError.of(HttpClient.isTransientResponse(HttpClientResponse.fromWeb(HttpClientRequest.get(url), new Response(null, { status: refused.status() }))) ? { _tag: 'Unavailable' } : { _tag: 'Missing' }, subject)(refused.statusText())),
                Effect.transposeOption,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const WebCaptureChromium = Layer.effect(
    WebCapture,
    Effect.gen(function* () {
        const { chromium } = yield* Effect.tryPromise({ try: () => import('playwright-core'), catch: PdfError.of({ _tag: 'Unavailable' }, 'playwright-core') });
        const browser = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => chromium.launch(), catch: PdfError.of({ _tag: 'Unavailable' }, 'Chromium') }));
        return {
            print: Effect.fn('WebCapture.print')(function* (source: Parameters<Print>[0], { standard, ...options }: NonNullable<Parameters<Print>[1]> = {}) {
                const page = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => browser.newPage(), catch: PdfError.of(ENGINE, 'page') }));
                yield* WebCapture.Source.match(source, {
                    Url: ({ url }) => navigate(page, url.href, url.href),
                    Html: ({ html, base }) =>
                        Option.match(base, {
                            onNone: () => Effect.tryPromise({ try: (signal) => page.setContent(html, { signal }), catch: PdfError.of(ENGINE, 'HTML source') }),
                            onSome: (url) =>
                                Effect.tryPromise({
                                    try: () =>
                                        page.route(
                                            (requested) => requested.href === url.href,
                                            (route) => route.fulfill({ contentType: 'text/html; charset=utf-8', body: html }),
                                            { times: 1 },
                                        ),
                                    catch: PdfError.of(ENGINE, url.href),
                                }).pipe(Effect.andThen(navigate(page, url.href, url.href))),
                        }),
                    Svg: ({ svg }) => navigate(page, `data:image/svg+xml,${encodeURIComponent(svg)}`, 'SVG source'),
                });
                const printed = yield* Effect.tryPromise({ try: () => page.pdf({ ...options, tagged: true, outline: true }), catch: PdfError.of(ENGINE, 'print') });
                return yield* Option.match(Option.fromUndefinedOr(standard), {
                    onNone: () => Effect.succeed(printed),
                    onSome: Effect.fnUntraced(function* (claimed) {
                        const document = yield* Document.open(printed);
                        const { info, language } = yield* Metadata.read(document);
                        yield* Effect.when(PdfError.of(NONCONFORMING, 'document title')(), Effect.succeed(info.Title === undefined));
                        yield* Effect.when(PdfError.of(NONCONFORMING, 'document language')(), Effect.succeed(Option.isNone(language)));
                        yield* Metadata.write(document, { info, claims: [claimed], displayTitle: true });
                        return yield* Document.save(document);
                    }, Effect.scoped),
                });
            }, Effect.scoped),
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebCaptureChromium };
