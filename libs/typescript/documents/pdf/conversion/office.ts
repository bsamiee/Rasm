import { Context, Effect, Layer, Match, Option, Record, Schema } from 'effect';
import { HttpClient, type HttpClientError, HttpClientRequest } from 'effect/http';
import { Standard } from '#/conformance/standard';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Source = { readonly name: string; readonly bytes: Uint8Array<ArrayBuffer> };
type Options = { readonly tagged?: true; readonly conformance?: typeof Conformance.Type } | { readonly tagged: false; readonly conformance?: never };

// --- [MODELS] --------------------------------------------------------------------------

const Conformance = Schema.TaggedUnion({
    Archive: { standard: Standard.pick(['1b', '2b', '3b', '4']) },
    Accessible: { archive: Schema.Option(Standard.pick(['1b', '2b', '3b'])) },
});

// --- [SERVICES] ------------------------------------------------------------------------

class Office extends Context.Service<Office, { readonly convert: (file: Source, options?: Options) => Effect.Effect<Uint8Array, PdfError> }>()('@rasm/pdf/conversion/office') {
    static readonly Conformance = Conformance;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const formats = Conformance.match({
    Archive: ({ standard }) => ({ nativePdfa: Standard.designation(standard) }),
    Accessible: ({ archive }) => ({ nativePdfua: Standard.designation('ua1'), ...Record.getSomes({ nativePdfa: Option.map(archive, Standard.designation) }) }),
});

const reason = Match.type<HttpClientError.HttpClientError>().pipe(
    Match.withReturnType<PdfError['reason']>(),
    Match.when(HttpClient.isTransientError, () => ({ _tag: 'Unavailable' })),
    Match.when({ reason: { _tag: 'StatusCodeError' } }, () => ({ _tag: 'Malformed' })),
    Match.orElse(() => ({ _tag: 'Engine', engine: 'gotenberg' })),
);

const layerGotenberg = (service: URL) =>
    Layer.effect(
        Office,
        HttpClient.HttpClient.pipe(
            Effect.map((client) => {
                const http = HttpClient.filterStatusOk(client);
                return {
                    convert: Effect.fn('Office.convert')(
                        function* (file: Source, { tagged, conformance }: Options = {}) {
                            const response = yield* http.execute(
                                HttpClientRequest.post(service).pipe(
                                    HttpClientRequest.appendUrl('/forms/libreoffice/convert'),
                                    HttpClientRequest.bodyFormDataRecord({ files: new File([file.bytes], file.name), nativeTaggedPdf: tagged, ...Option.fromUndefinedOr(conformance).pipe(Option.map(formats), Option.getOrUndefined) }),
                                ),
                            );
                            return new Uint8Array(yield* response.arrayBuffer);
                        },
                        (effect, { name }) => Effect.mapError(effect, (error) => PdfError.of(reason(error), name, error)),
                    ),
                };
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Office, layerGotenberg };
