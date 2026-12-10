import { assert, expect, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Keychain } from '@rasm/darwin/frameworks/keychain';
import { Effect, Result, Schema } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Plist = Parameters<CoreFoundation['Service']['createValue']>[0];

// --- [OPERATIONS] ----------------------------------------------------------------------

const matching = Effect.fnUntraced(function* (query: Plist, response: Plist, status: number = 0) {
    const native = yield* Ffi.make;
    const cf = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native));
    const copyMatching = vi.fn<(...args: Parameters<Ffi['Service']['functions']['SecItemCopyMatching']>) => ReturnType<Ffi['Service']['functions']['SecItemCopyMatching']>>((encoded, result) => {
        assertSome(cf.readValue(Schema.decodeUnknownSync(Schema.BigInt)(encoded)), query);
        const out = Schema.decodeUnknownSync(Schema.instanceOf(BigUint64Array))(result);
        using stack = new DisposableStack();
        const held = Result.getOrThrow(cf.createValue(response, stack));
        out[0] = native.functions.CFRetain(held);
        return status;
    });
    const forbidden = Object.assign(
        (): never => {
            throw new Error('Keychain test must not invoke any native SecItem operation');
        },
        { pointer: 0n },
    );
    const fake = {
        ...native,
        functions: {
            ...native.functions,
            SecItemCopyMatching: Object.assign(copyMatching, { pointer: 0n }),
            SecItemAdd: forbidden,
            SecItemUpdate: forbidden,
            SecItemDelete: forbidden,
        },
    };
    const service = yield* Keychain.make.pipe(Effect.provideService(Ffi, fake), Effect.provideService(CoreFoundation, cf));
    return { service, copyMatching };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    {
        label: 'generic password class retains four-character numeric type even when it equals a known key type',
        raw: { class: 'genp', type: 42, labl: 'synthetic metadata', unmapped: false },
        expected: { kSecClass: 'kSecClassGenericPassword', kSecAttrType: 42, kSecAttrLabel: 'synthetic metadata', unmapped: false },
    },
    {
        label: 'key class resolves the same numeric type as an algorithm',
        raw: { class: 'keys', type: '42', kcls: 0, labl: 'synthetic public metadata' },
        expected: { kSecClass: 'kSecClassKey', kSecAttrKeyType: 'kSecAttrKeyTypeRSA', kSecAttrKeyClass: 'kSecAttrKeyClassPublic', kSecAttrLabel: 'synthetic public metadata' },
    },
    {
        label: 'key class attribute identifies an unclassified record with an unrecognized algorithm',
        raw: { type: '987', kcls: '0' },
        expected: { kSecAttrKeyType: '987', kSecAttrKeyClass: 'kSecAttrKeyClassPublic' },
    },
    {
        label: 'ordinary unclassified numeric type is not interpreted as a key algorithm',
        raw: { type: 987 },
        expected: { kSecAttrType: 987 },
    },
] as const)(
    '$label',
    Effect.fnUntraced(function* ({ raw, expected }) {
        const { service, copyMatching } = yield* matching({ r_Attributes: true }, raw);
        assertSome(yield* service.find({ kSecReturnAttributes: true }), expected);

        expect(copyMatching).toHaveBeenCalledOnce();
    }),
);

it.effect(
    'uses the requested class when returned attributes omit class and resolves each entry of an array',
    Effect.fnUntraced(function* () {
        const query = { kSecClass: 'kSecClassKey', kSecReturnAttributes: true, kSecMatchLimit: 'kSecMatchLimitAll', kSecAttrLabel: 'synthetic' } as const satisfies Parameters<Keychain['Service']['find']>[0];
        const raw = [
            { type: 73, kcls: '0' },
            { type: '42', kcls: '2' },
        ];
        const { service, copyMatching } = yield* matching({ class: 'keys', r_Attributes: true, m_Limit: 'm_LimitAll', labl: 'synthetic' }, raw);
        assertSome(yield* service.find(query), [
            { kSecAttrKeyType: 'kSecAttrKeyTypeECSECPrimeRandom', kSecAttrKeyClass: 'kSecAttrKeyClassPublic' },
            { kSecAttrKeyType: 'kSecAttrKeyTypeRSA', kSecAttrKeyClass: 'kSecAttrKeyClassSymmetric' },
        ]);

        expect(copyMatching).toHaveBeenCalledOnce();
    }),
);

it.effect(
    'returns absence for item-not-found instead of interpreting the native result',
    Effect.fnUntraced(function* () {
        const { service, copyMatching } = yield* matching({ class: 'cert' }, { labl: 'discarded' }, -25_300);
        assertNone(yield* service.find({ kSecClass: 'kSecClassCertificate' }));

        expect(copyMatching).toHaveBeenCalledOnce();
    }),
);

it.effect(
    'keeps authentication failure distinct from item-not-found',
    Effect.fnUntraced(function* () {
        const { service, copyMatching } = yield* matching({ class: 'cert' }, { labl: 'discarded' }, -25_293);
        assert.strictEqual((yield* Effect.flip(service.find({ kSecClass: 'kSecClassCertificate' }))).reason._tag, 'PermissionDenied');

        expect(copyMatching).toHaveBeenCalledOnce();
    }),
);
