import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { assert, describe, it } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALL = { module: 'fixture', method: 'read', pathOrDescriptor: 17 };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Darwin ffi', () => {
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
        assert.deepStrictEqual(decoded, {
            signedByte: -128,
            unsignedByte: 254,
            signedShort: -300,
            unsignedShort: 60_000,
            signedInt: 305_419_896,
            unsignedInt: 2_309_737_967,
            signedLong: -305_419_896n,
            unsignedLong: 18_364_758_544_493_064_720n,
            single: -1.5,
            double: 4.5,
            text: 'hé',
        });
    });

    it('does not consume the next field when a C string has no terminator', () => {
        const fields = { text: { offset: 1, type: 'cstring', size: 3 }, marker: { offset: 4, type: 'u8' } } as const;
        assert.deepStrictEqual(Ffi.decodeStruct(fields)(Buffer.from('!abcX')), { text: 'abc', marker: 88 });
    });

    it.effect('decodes numeric and string enums and rejects nonmembers with context', () =>
        Effect.gen(function* () {
            assert.strictEqual(yield* Ffi.decodeEnum({ Idle: 1, Running: 7 }, 7, CALL), 'Running');
            assert.strictEqual(yield* Ffi.decodeEnum({ Read: 'r', Write: 'w' }, 'r', CALL), 'Read');
            const failure = yield* Effect.flip(Ffi.decodeEnum({ Idle: 1, Running: 7 }, 0, CALL));
            assert.include(failure.reason, { _tag: 'InvalidData', ...CALL });
            assert.match(failure.reason.message, /0 matches none of Idle or Running/u);
        }),
    );

    it.each([
        { group: sdk.enumerations.kern_return_t, code: 8, name: 'KERN_NO_ACCESS', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 53, name: 'KERN_DENIED', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 2, name: 'KERN_PROTECTION_FAILURE', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 56, name: 'KERN_NOT_FOUND', tag: 'NotFound' },
        { group: sdk.enumerations.kern_return_t, code: 49, name: 'KERN_OPERATION_TIMED_OUT', tag: 'TimedOut' },
        { group: sdk.enumerations.OSStatus, code: -25_300, name: 'errSecItemNotFound', tag: 'NotFound' },
        { group: sdk.enumerations.OSStatus, code: -67_068, name: 'errSecCSStaticCodeNotFound', tag: 'NotFound' },
        { group: sdk.enumerations.OSStatus, code: -67_065, name: 'errSecCSNoSuchCode', tag: 'NotFound' },
        { group: sdk.enumerations.OSStatus, code: -25_299, name: 'errSecDuplicateItem', tag: 'AlreadyExists' },
        { group: sdk.enumerations.OSStatus, code: -25_293, name: 'errSecAuthFailed', tag: 'PermissionDenied' },
        { group: sdk.enumerations.OSStatus, code: -25_308, name: 'errSecInteractionNotAllowed', tag: 'PermissionDenied' },
        { group: sdk.enumerations.OSStatus, code: -34_018, name: 'errSecMissingEntitlement', tag: 'PermissionDenied' },
        { group: sdk.enumerations.OSStatus, code: -67_062, name: 'errSecCSUnsigned', tag: 'InvalidData' },
        { group: sdk.enumerations.OSStatus, code: -67_061, name: 'errSecCSSignatureFailed', tag: 'InvalidData' },
        { group: sdk.enumerations.OSStatus, code: -67_050, name: 'errSecCSReqFailed', tag: 'InvalidData' },
        { group: sdk.enumerations.notify_status, code: 7, name: 'NOTIFY_STATUS_NOT_AUTHORIZED', tag: 'PermissionDenied' },
        { group: sdk.enumerations.kern_return_t, code: 3, name: 'KERN_NO_SPACE', tag: 'Unknown' },
        { group: sdk.enumerations.notify_status, code: 12_345, name: '12345', tag: 'Unknown' },
    ] as const)('maps $name to $tag while retaining the caller and status', ({ group, code, name, tag }) => {
        const error = Ffi.failStatus<string>(group, code, { ...CALL, description: 'native failure' });
        assert.include(error.reason, { _tag: tag, ...CALL, description: `native failure (${name})` });
    });

    it.live('clears stale errno and distinguishes a reported errno from a successful zero', () =>
        Effect.gen(function* () {
            const { ffi, functions, checkErrno } = yield* Ffi.make;
            ffi.setInt32(functions.__error(), 0, constants.errno.ENOENT);
            assert.strictEqual(yield* checkErrno(CALL, () => 0), 0);
            const failure = yield* Effect.flip(
                checkErrno(CALL, () => {
                    ffi.setInt32(functions.__error(), 0, constants.errno.EACCES);
                    return 0;
                }),
            );
            assert.include(failure.reason, { _tag: 'PermissionDenied', ...CALL });
            const negative = yield* Effect.flip(
                checkErrno(CALL, () => {
                    ffi.setInt32(functions.__error(), 0, constants.errno.ENOENT);
                    return -1;
                }),
            );
            assert.include(negative.reason, { _tag: 'NotFound', ...CALL });
            assert.strictEqual(
                yield* checkErrno(
                    CALL,
                    () => -1,
                    () => false,
                ),
                -1,
            );
        }),
    );

    it.live('rejects failed Mach calls even without a POSIX errno', () =>
        Effect.gen(function* () {
            const { checkMach } = yield* Ffi.make;
            assert.strictEqual(yield* checkMach(CALL, () => 0), 0);
            const error = yield* Effect.flip(checkMach(CALL, () => 2));
            assert.include(error.reason, { _tag: 'PermissionDenied', ...CALL });
            assert.include(error.reason.message, 'KERN_PROTECTION_FAILURE');
        }),
    );
});
