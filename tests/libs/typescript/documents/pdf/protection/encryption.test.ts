import { assert, describe, it } from '@effect/vitest';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Effect } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('password protection', () => {
    it.effect.each([
        { name: 'user', password: 'user-secret', owner: false },
        { name: 'owner', password: 'owner-secret', owner: true },
    ])(
        'admits the $name password and withholds modification',
        Effect.fnUntraced(function* ({ password, owner }) {
            const locked = yield* Encryption.protect(yield* samplePdf({}), { userPassword: 'user-secret', ownerPassword: 'owner-secret', permissions: { modify: false } });
            const read = yield* qpdf(locked, password);
            assert.deepStrictEqual([read('encrypt', 'ownerpasswordmatched'), read('encrypt', 'userpasswordmatched'), read('encrypt', 'capabilities', 'modify'), read('encrypt', 'capabilities', 'extract')], [owner, !owner, false, true]);
        }),
    );

    it.effect.each([
        { name: 'the owner password', password: 'owner-secret', options: {} },
        { name: 'the user password of a caller that ignores permissions', password: 'user-secret', options: { ignorePermissions: true } },
    ])(
        'removes protection with $name',
        Effect.fnUntraced(function* ({ password, options }) {
            const locked = yield* Encryption.protect(yield* samplePdf({ lines: ['Confidential'] }), { userPassword: 'user-secret', ownerPassword: 'owner-secret', permissions: { modify: false } });
            const unlocked = yield* Encryption.unprotect(locked, password, options);
            const read = yield* qpdf(unlocked);
            const text = (yield* Text.extract({ document: yield* Document.open(unlocked), index: 0 })).text();
            assert.deepStrictEqual([read('encrypt', 'encrypted'), text.trim()], [false, 'Confidential']);
        }),
    );

    it.effect.each([
        { name: 'the user password of a document that withholds modification', password: 'user-secret', expected: 'PasswordRequired' },
        { name: 'a wrong password', password: 'wrong-secret', expected: 'PasswordRejected' },
    ])(
        'refuses to remove protection with $name',
        Effect.fnUntraced(function* ({ password, expected }) {
            const locked = yield* Encryption.protect(yield* samplePdf({}), { userPassword: 'user-secret', ownerPassword: 'owner-secret', permissions: { modify: false } });
            const { reason } = yield* Encryption.unprotect(locked, password).pipe(Effect.flip);
            assert.strictEqual(reason._tag, expected);
        }),
    );

    it.effect(
        'calls bytes that hold no document malformed',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Encryption.protect(new Uint8Array([1, 2, 3]), { userPassword: 'a', ownerPassword: 'b' }).pipe(Effect.flip);
            assert.deepStrictEqual(reason, { _tag: 'Malformed' });
        }),
    );
});
