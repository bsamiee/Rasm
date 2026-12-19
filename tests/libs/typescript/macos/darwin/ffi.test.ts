import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { assert, describe, it } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALL = { module: 'darwin', method: 'read', pathOrDescriptor: 17 };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Ffi, () => {
    it('decodes unaligned native scalars and a bounded UTF-8 C string from a sliced view', () => {
        const bytes = Buffer.from('ffff80fed4fe60ea78563412efcdab8988a9cbedffffffff1032547698badcfe0000c0bf000000000000124068c3a900ff7f', 'hex');
        const decoded = Ffi.decodeStruct({
            signedByte: { offset: 0, type: 'i8' },
            unsignedByte: { offset: 1, type: 'u8' },
            signedShort: { offset: 2, type: 'i16' },
            unsignedShort: { offset: 4, type: 'u16' },
            signedInt: { offset: 6, type: 'i32' },
            unsignedInt: { offset: 10, type: 'u32' },
            signedLong: { offset: 14, type: 'i64' },
            unsignedLong: { offset: 22, type: 'u64' },
            single: { offset: 30, type: 'f32' },
            double: { offset: 34, type: 'f64' },
            text: { offset: 42, type: 'cstring', size: 5 },
        })(bytes.subarray(2));
        assert.deepStrictEqual(decoded, { signedByte: -128, unsignedByte: 254, signedShort: -300, unsignedShort: 60_000, signedInt: 305_419_896, unsignedInt: 2_309_737_967, signedLong: -305_419_896n, unsignedLong: 18_364_758_544_493_064_720n, single: -1.5, double: 4.5, text: 'hé' });
    });

    it('ends a C string at its field size or its first NUL and rejects fields outside the byte view', () => {
        const fields = { text: { offset: 1, type: 'cstring', size: 3 }, empty: { offset: 4, type: 'cstring', size: 2 }, marker: { offset: 6, type: 'u8' } } as const;
        const bytes = Buffer.from('!abc\0QX');
        assert.deepStrictEqual(Ffi.decodeStruct(fields)(bytes), { text: 'abc', empty: '', marker: 88 });
        const short = bytes.subarray(0, 3);
        assert.throws(() => {
            Ffi.decodeStruct({ scalar: { offset: 1, type: 'u32' } })(short);
        }, RangeError);
        assert.throws(() => {
            Ffi.decodeStruct({ text: fields.text })(short);
        }, RangeError);
    });

    it.effect(
        'names an enumeration member and refuses a value outside the enumeration',
        Effect.fnUntraced(function* () {
            assert.strictEqual(yield* Ffi.decodeEnum({ Idle: 1, Running: 7 }, 7, CALL), 'Running');
            const failure = yield* Effect.flip(Ffi.decodeEnum({ Idle: 1, Running: 7 }, 0, CALL));
            assert.include(failure.reason, { _tag: 'InvalidData', ...CALL });
            assert.match(failure.reason.message, /0 matches none of Idle or Running/v);
        }),
    );

    it.each([
        { group: sdk.enumerations.kern_return_t, code: 8, description: 'native failure', expected: 'native failure (KERN_NO_ACCESS)', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 8, description: undefined, expected: 'KERN_NO_ACCESS', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 3, description: 'native failure', expected: 'native failure (KERN_NO_SPACE)', tag: 'Unknown' },
        { group: sdk.enumerations.notify_status, code: 12_345, description: 'native failure', expected: 'native failure (12345)', tag: 'Unknown' },
    ] as const)('reports status $code as $tag, described as $expected', ({ group, code, description, expected, tag }) => {
        const error = Ffi.failStatus<string>(group, code, { ...CALL, description });
        assert.include(error.reason, { _tag: tag, ...CALL, description: expected });
    });

    it.effect(
        'ignores an errno an earlier call left',
        Effect.fnUntraced(function* () {
            const { ffi, functions, checkErrno } = yield* Ffi.make;
            ffi.setInt32(functions.__error(), 0, constants.errno.ENOENT);
            assert.strictEqual(yield* checkErrno(CALL, () => 0), 0);
        }),
    );

    it.effect.each([
        { result: 0, errno: constants.errno.EACCES, tag: 'PermissionDenied' },
        { result: -1, errno: constants.errno.ENOENT, tag: 'NotFound' },
    ] as const)(
        'fails a call returning $result with errno $errno as $tag',
        Effect.fnUntraced(function* ({ result, errno, tag }) {
            const { ffi, functions, checkErrno } = yield* Ffi.make;
            const failure = yield* Effect.flip(
                checkErrno(CALL, () => {
                    ffi.setInt32(functions.__error(), 0, errno);
                    return result;
                }),
            );
            assert.include(failure.reason, { _tag: tag, ...CALL });
        }),
    );

    it.effect(
        'returns a negative result its caller does not count as a failure',
        Effect.fnUntraced(function* () {
            const { checkErrno } = yield* Ffi.make;
            const result = yield* checkErrno(
                CALL,
                () => -1,
                () => false,
            );
            assert.strictEqual(result, -1);
        }),
    );

    it.effect(
        'fails a Mach call on any status but KERN_SUCCESS',
        Effect.fnUntraced(function* () {
            const { checkMach } = yield* Ffi.make;
            assert.strictEqual(yield* checkMach(CALL, () => 0), 0);
            const error = yield* Effect.flip(checkMach(CALL, () => 2));
            assert.include(error.reason, { _tag: 'PermissionDenied', ...CALL });
            assert.include(error.reason.message, 'KERN_PROTECTION_FAILURE');
        }),
    );
});
