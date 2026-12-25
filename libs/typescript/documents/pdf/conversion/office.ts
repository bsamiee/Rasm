import { Context, Effect, Match, Option, Record, Redacted, Schema, UndefinedOr } from 'effect';
import { HttpClient, type HttpClientError, HttpClientRequest } from 'effect/http';
import { Standard } from '#/conformance/standard';
import { PdfDocument } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

const Conformance = Schema.TaggedUnion({ Archival: { standard: Standard.pick(['1b', '2b', '3b', '4']) }, Accessible: { archival: Schema.Option(Standard.pick(['1b', '2b', '3b'])) } });

class OfficeConversion extends Context.Service<OfficeConversion>()('@rasm/pdf/conversion/office/OfficeConversion', {
    make: Effect.fnUntraced(function* (service: URL) {
        const http = HttpClient.filterStatusOk(yield* HttpClient.HttpClient);
        return {
            convert: Effect.fn('OfficeConversion.convert')(function* (
                { bytes, name }: { readonly name: string; readonly bytes: Uint8Array<ArrayBuffer> },
                { password, tagged, conformance }: { readonly password?: Redacted.Redacted<string> } & ({ readonly tagged?: true; readonly conformance?: typeof Conformance.Type } | { readonly tagged: false; readonly conformance?: never }) = {},
            ) {
                const converted = yield* http
                    .execute(HttpClientRequest.post(service).pipe(HttpClientRequest.appendUrl('/forms/libreoffice/convert'), HttpClientRequest.bodyFormDataRecord({ files: new File([bytes], name), password: UndefinedOr.map(password, Redacted.value), nativeTaggedPdf: tagged, ...UndefinedOr.map(conformance, formats) })))
                    .pipe(
                        Effect.flatMap((response) => response.arrayBuffer),
                        Effect.mapError((error) => PdfError.of(reason(error), name, error)),
                    );
                return yield* PdfDocument.open(new Uint8Array(converted));
            }),
        } as const;
    }),
}) {
    static readonly Conformance = Conformance;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formats = Conformance.match({ Archival: ({ standard }) => ({ nativePdfa: Standard.designation(standard) }), Accessible: ({ archival }) => ({ nativePdfua: Standard.designation('ua1'), ...Record.getSomes({ nativePdfa: Option.map(archival, Standard.designation) }) }) });

const reason = Match.type<HttpClientError.HttpClientError>().pipe(
    Match.withReturnType<PdfError['reason']>(),
    Match.when(HttpClient.isTransientError, () => ({ _tag: 'Unavailable' })),
    Match.when({ reason: { _tag: 'StatusCodeError' } }, ({ reason: { response } }) => (response.status === 400 ? { _tag: 'Malformed' } : { _tag: 'Failed', engine: 'gotenberg', code: response.status })),
    Match.orElse(() => ({ _tag: 'Failed', engine: 'gotenberg' })),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { OfficeConversion };
