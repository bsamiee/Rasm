import { assert, describe, it } from '@effect/vitest';
import { Formats } from '@rasm/pdf/conversion/formats';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Effect } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const source = (media: string, bytes: Uint8Array) => Formats.Source.make({ media: new MIMEType(media), bytes });

const markup = source('text/html', new TextEncoder().encode('<p>Chapter</p>'));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('source formats', () => {
    it.effect.each([
        {
            name: 'keeps the size of each source page',
            options: { layout: { size: { width: 200, height: 300 }, em: 12 } },
            expected: [
                [0, 0, 100, 50],
                [0, 0, 60, 80],
                [0, 0, 200, 300],
            ],
        },
        {
            name: 'draws every source page on the size asked for',
            options: { page: { size: { width: 300, height: 400 } } },
            expected: [
                [0, 0, 300, 400],
                [0, 0, 300, 400],
                [0, 0, 300, 400],
            ],
        },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ options, expected }) {
            const read = yield* qpdf(yield* Formats.document([source('application/pdf', yield* samplePdf({ width: 100, height: 50 }, { width: 60, height: 80 })), markup], options));
            assert.deepStrictEqual(
                [0, 1, 2, 3].map((page) => read('pages', page, 'object', '/MediaBox')),
                [...expected, undefined],
            );
        }),
    );

    it.effect(
        'names why it refuses a source',
        Effect.fnUntraced(function* () {
            const locked = yield* Encryption.protect(yield* samplePdf({}), { userPassword: 'user', ownerPassword: 'owner' });
            const refusals = yield* Effect.forEach([source('application/x-unknown', new Uint8Array([1])), source('image/png', new Uint8Array([0x89, 0x50, 0, 0])), source('application/pdf', new TextEncoder().encode('%PDF-bad')), source('application/pdf', locked)], (refused) =>
                Effect.flip(Formats.document([markup, refused])),
            );
            assert.containSubset(refusals, [{ reason: { _tag: 'Unsupported', engine: 'mupdf' } }, { reason: { _tag: 'Malformed' } }, { reason: { _tag: 'Malformed' } }, { reason: { _tag: 'PasswordRequired' } }]);
        }),
    );

    it.effect(
        'refuses a page without width',
        Effect.fnUntraced(function* () {
            const { _tag } = yield* Formats.document([markup], { page: { size: { width: 0, height: 100 } } }).pipe(Effect.flip);
            assert.strictEqual(_tag, 'SchemaError');
        }),
    );
});
