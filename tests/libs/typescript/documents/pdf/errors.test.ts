import { assert, describe, it } from '@effect/vitest';
import { Assembly } from '@rasm/pdf/assembly';
import { Document } from '@rasm/pdf/document';
import { PdfError } from '@rasm/pdf/errors';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Effect } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('PDF errors', () => {
    it('spells a suggested standard by its ISO designation', () => {
        assert.include(PdfError.of({ _tag: 'Nonconforming', engine: 'kura', suggested: '2b' }, 'document').message, 'PDF/A-2b');
    });

    it.effect.each([
        { entry: 'Document.open', refusal: (bytes: Uint8Array) => Effect.flip(Document.open(bytes)) },
        { entry: 'Assembly.merge', refusal: (bytes: Uint8Array) => Effect.flip(Assembly.merge([{ bytes }])) },
        { entry: 'Encryption.protect', refusal: (bytes: Uint8Array) => Effect.flip(Encryption.protect(bytes, { userPassword: 'user', ownerPassword: 'owner' })) },
    ])(
        'calls bytes that hold no document malformed in $entry',
        Effect.fnUntraced(function* ({ refusal }) {
            const error = yield* refusal(new TextEncoder().encode('%PDF-bad'));
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual(error.reason, { _tag: 'Malformed' });
        }),
    );
});
