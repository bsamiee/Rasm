import { assert, describe, it } from '@effect/vitest';
import { Office } from '@rasm/pdf/conversion/office';
import { Effect, Option, Schema } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const gotenberg = (answer: (form: FormData) => Response) =>
    Office.make(new URL('http://gotenberg.local')).pipe(
        Effect.provideService(
            HttpClient.HttpClient,
            HttpClient.make((request, url) => Effect.succeed(HttpClientResponse.fromWeb(request, `${request.method} ${url.href}` === 'POST http://gotenberg.local/forms/libreoffice/convert' && request.body._tag === 'FormData' ? answer(request.body.formData) : new Response(null, { status: 404 })))),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('office conversion', () => {
    it.effect.each([
        { options: undefined, fields: {} },
        { options: { tagged: false }, fields: { nativeTaggedPdf: 'false' } },
        { options: { tagged: true, conformance: Office.Conformance.cases.Archive.make({ standard: '2b' }) }, fields: { nativeTaggedPdf: 'true', nativePdfa: 'PDF/A-2b' } },
        { options: { conformance: Office.Conformance.cases.Accessible.make({ archive: Option.none() }) }, fields: { nativePdfua: 'PDF/UA-1' } },
        { options: { conformance: Office.Conformance.cases.Accessible.make({ archive: Option.some('3b') }) }, fields: { nativePdfua: 'PDF/UA-1', nativePdfa: 'PDF/A-3b' } },
    ] as const)(
        'posts the file with $fields and answers with the converted bytes',
        Effect.fnUntraced(function* ({ options, fields }) {
            const office = yield* gotenberg((form) => Response.json(Object.fromEntries([...form].map(([key, value]) => [key, typeof value === 'string' ? value : [value.name, value.size]]))));
            const converted = yield* office.convert({ name: 'report.docx', bytes: new Uint8Array([1, 2, 3]) }, options);
            assert.deepStrictEqual(yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown))(new TextDecoder().decode(converted)), { files: ['report.docx', 3], ...fields });
        }),
    );

    it.effect.each([
        { status: 503, expected: { _tag: 'Unavailable' } },
        { status: 400, expected: { _tag: 'Malformed' } },
    ])(
        'answers status $status with $expected._tag',
        Effect.fnUntraced(function* ({ status, expected }) {
            const office = yield* gotenberg(() => new Response(null, { status }));
            const { reason } = yield* office.convert({ name: 'broken.docx', bytes: new Uint8Array([1]) }).pipe(Effect.flip);
            assert.deepStrictEqual(reason, expected);
        }),
    );
});
