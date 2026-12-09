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
    // --- [CONSTRUCTORS]

    static readonly Conformance = Conformance;

    static readonly layerGotenberg = (service: URL) => Layer.effect(Office, HttpClient.HttpClient.pipe(Effect.map((client) => ({ convert: Office.#gotenberg(HttpClient.filterStatusOk(client), service) }))));

    // --- [GOTENBERG]

    static readonly #gotenberg = (http: HttpClient.HttpClient, service: URL) =>
        Effect.fn('Office.convert')(
            function* (file: Source, { tagged, conformance }: Options = {}) {
                const response = yield* http.execute(
                    HttpClientRequest.post(service).pipe(
                        HttpClientRequest.appendUrl('/forms/libreoffice/convert'),
                        HttpClientRequest.bodyFormDataRecord({ files: new File([file.bytes], file.name), nativeTaggedPdf: tagged, ...Option.fromUndefinedOr(conformance).pipe(Option.map(Office.#formats), Option.getOrUndefined) }),
                    ),
                );
                return new Uint8Array(yield* response.arrayBuffer);
            },
            (effect, { name }) => Effect.mapError(effect, (error) => PdfError.of(Office.#reason(error), name, error)),
        );

    static readonly #formats = Conformance.match({
        Archive: ({ standard }) => ({ nativePdfa: Standard.designation(standard) }),
        Accessible: ({ archive }) => ({ nativePdfua: Standard.designation('ua1'), ...Record.getSomes({ nativePdfa: Option.map(archive, Standard.designation) }) }),
    });

    static readonly #reason = (error: HttpClientError.HttpClientError): PdfError['reason'] =>
        Match.value(error).pipe(
            Match.withReturnType<PdfError['reason']>(),
            Match.when(HttpClient.isTransientError, () => ({ _tag: 'Unavailable' })),
            Match.when({ reason: { _tag: 'StatusCodeError' } }, () => ({ _tag: 'Malformed' })),
            Match.orElse(() => ({ _tag: 'Engine', engine: 'gotenberg' })),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Office };
