import { createServer } from 'node:http';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { Office } from '@rasm/pdf/conversion/office';
import { Effect, FileSystem, Layer, Option, Schema } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse, Multipart } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown));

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
        return yield* refusal === undefined ? FileSystem.FileSystem.use(({ readFile }) => readFile(path)).pipe(Effect.map((bytes) => HttpServerResponse.jsonUnsafe({ files: [name, bytes.toHex()], ...fields }))) : Effect.succeed(HttpServerResponse.empty({ status: refusal.status }));
    }),
);
const gotenberg = HttpServer.addressFormattedWith((address) => Office.make(new URL(address)));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provideMerge(HttpRouter.serve(peer, { disableListenLog: true, disableLogger: true }), Layer.merge(layer(createServer, { port: 0, host: '127.0.0.1' }), FetchHttpClient.layer)), { excludeTestServices: true })('office conversion', (suite) => {
    suite.effect.each([
        { options: undefined, fields: {} },
        { options: { tagged: false }, fields: { nativeTaggedPdf: 'false' } },
        { options: { tagged: true, conformance: Office.Conformance.cases.Archive.make({ standard: '2b' }) }, fields: { nativeTaggedPdf: 'true', nativePdfa: 'PDF/A-2b' } },
        { options: { conformance: Office.Conformance.cases.Accessible.make({ archive: Option.none() }) }, fields: { nativePdfua: 'PDF/UA-1' } },
        { options: { conformance: Office.Conformance.cases.Accessible.make({ archive: Option.some('3b') }) }, fields: { nativePdfua: 'PDF/UA-1', nativePdfa: 'PDF/A-3b' } },
    ] as const)(
        'posts the file with $fields and answers with the converted bytes',
        Effect.fnUntraced(function* ({ options, fields }) {
            const office = yield* gotenberg;
            const converted = yield* office.convert({ name: 'report.docx', bytes: Uint8Array.of(0x80, 0x01, 0xff) }, options);
            assert.deepStrictEqual(yield* decode(new TextDecoder().decode(converted)), { files: ['report.docx', '8001ff'], ...fields });
        }),
    );

    suite.effect.each(Array.from(refusals, ([name, refusal]) => ({ name, ...refusal })))(
        'maps status $status to its conversion error',
        Effect.fnUntraced(function* ({ name, expected }) {
            const office = yield* gotenberg;
            const { reason, subject } = yield* office.convert({ name, bytes: Uint8Array.of(1) }).pipe(Effect.flip);
            assert.deepStrictEqual([reason, subject], [{ _tag: expected }, name]);
        }),
    );
});
