import { createServer } from 'node:http';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { OfficeConversion } from '@rasm/pdf/conversion/office';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { Effect, FileSystem, Layer, Option, Schema } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse, Multipart } from 'effect/http';
import { samplePdf } from '#/sample-pdf';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeEffect(Json);
const encode = Schema.encodeEffect(Json);

// --- [FIXTURES] ------------------------------------------------------------------------

const refusals = new Map([
    ['overloaded.docx', { status: 503, expected: 'Unavailable' }],
    ['broken.docx', { status: 400, expected: 'Malformed' }],
]);

const form = HttpServerRequest.schemaBodyMultipart(Schema.StructWithRest(Schema.Struct({ files: Schema.NonEmptyArray(Multipart.PersistedFileSchema) }), [Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String), Multipart.FilesSchema]))]));

const peer = HttpRouter.add(
    'POST',
    '/forms/libreoffice/convert',
    Effect.gen(function* () {
        const {
            files: [{ name, path }],
            ...fields
        } = yield* form;
        const refusal = refusals.get(name);
        return yield* refusal === undefined
            ? Effect.gen(function* () {
                  const bytes = yield* FileSystem.FileSystem.use(({ readFile }) => readFile(path));
                  const document = yield* samplePdf({});
                  yield* Metadata.write(document, { info: { Title: name, Subject: bytes.toHex(), Keywords: yield* encode(fields) } });
                  return HttpServerResponse.uint8Array(yield* document.save());
              })
            : Effect.succeed(HttpServerResponse.empty({ status: refusal.status }));
    }),
);

const openOffice = HttpServer.addressFormattedWith((address) => OfficeConversion.make(new URL(address)));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provideMerge(HttpRouter.serve(peer, { disableListenLog: true, disableLogger: true }), Layer.merge(layer(createServer, { port: 0, host: '127.0.0.1' }), FetchHttpClient.layer)), { excludeTestServices: true })('office conversion', (suite) => {
    suite.effect.each([
        { options: { tagged: false }, fields: { nativeTaggedPdf: 'false' } },
        { options: { tagged: true, conformance: OfficeConversion.Conformance.cases.Archival.make({ standard: '2b' }) }, fields: { nativeTaggedPdf: 'true', nativePdfa: 'PDF/A-2b' } },
        { options: { conformance: OfficeConversion.Conformance.cases.Accessible.make({ archival: Option.some('3b') }) }, fields: { nativePdfua: 'PDF/UA-1', nativePdfa: 'PDF/A-3b' } },
    ] as const)(
        'posts the file with $fields and opens the PDF it answers with',
        Effect.fnUntraced(function* ({ options, fields }) {
            const office = yield* openOffice;
            const converted = yield* office.convert({ name: 'report.docx', bytes: Uint8Array.of(0x80, 0x01, 0xff) }, options);
            const { info } = yield* Metadata.read(converted);
            assert.deepStrictEqual([info.Title, info.Subject, yield* decode(info.Keywords ?? '')], ['report.docx', '8001ff', fields]);
        }),
    );

    suite.effect.each(Array.from(refusals, ([name, refusal]) => ({ name, ...refusal })))(
        'maps status $status to its conversion error',
        Effect.fnUntraced(function* ({ name, expected }) {
            const office = yield* openOffice;
            const { reason, subject } = yield* office.convert({ name, bytes: Uint8Array.of(1) }).pipe(Effect.flip);
            assert.deepStrictEqual([reason, subject], [{ _tag: expected }, name]);
        }),
    );
});
