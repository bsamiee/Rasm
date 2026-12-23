import { Buffer } from 'node:buffer';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Keychain } from '@rasm/darwin/frameworks/keychain';
import { Effect, Layer, Option, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePointer = Schema.decodeUnknownSync(Schema.BigInt);

// --- [FIXTURES] ------------------------------------------------------------------------

const answering = Effect.fnUntraced(function* (response: Parameters<CoreFoundation['Service']['createValue']>[0], status: number = 0) {
    const [{ functions }, cf, stack] = yield* Effect.all([Ffi, CoreFoundation, Ffi.scopedStack]);
    const held = yield* Effect.fromResult(cf.createValue(response, stack));
    return (_query: unknown, result: unknown) => {
        assertInstanceOf(result, BigUint64Array);
        result.set([functions.CFRetain(held)]);
        return status;
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Keychain, Keychain.make).pipe(Layer.provideMerge(Layer.effect(CoreFoundation, CoreFoundation.make)), Layer.provideMerge(Layer.effect(Ffi, Ffi.make))))('Keychain', (suite) => {
    suite.effect.each([
        { name: 'a generic password type equal to a key algorithm as a type', raw: { class: 'genp', type: 42, labl: 'account metadata', unmapped: false }, expected: { kSecClass: 'kSecClassGenericPassword', kSecAttrType: 42, kSecAttrLabel: 'account metadata', unmapped: false } },
        { name: 'a key type as its algorithm', raw: { class: 'keys', type: '42', kcls: 0, labl: 'public metadata' }, expected: { kSecClass: 'kSecClassKey', kSecAttrKeyType: 'kSecAttrKeyTypeRSA', kSecAttrKeyClass: 'kSecAttrKeyClassPublic', kSecAttrLabel: 'public metadata' } },
        { name: 'the unknown type of an unclassified item with a key class as an algorithm', raw: { type: '987', kcls: '0' }, expected: { kSecAttrKeyType: '987', kSecAttrKeyClass: 'kSecAttrKeyClassPublic' } },
        { name: 'the known algorithm of an unclassified item as an algorithm', raw: { type: 42 }, expected: { kSecAttrKeyType: 'kSecAttrKeyTypeRSA' } },
        { name: 'the unknown type of an unclassified item as a type', raw: { type: 987 }, expected: { kSecAttrType: 987 } },
    ] as const)(
        'reads $name',
        Effect.fnUntraced(function* ({ raw, expected }) {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            vi.spyOn(functions, 'SecItemCopyMatching').mockImplementation(yield* answering(raw));
            assertSome(yield* keychain.find({ kSecReturnAttributes: true }), expected);
        }),
    );

    suite.effect(
        'reads every item of a list under the class the query asked for',
        Effect.fnUntraced(function* () {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            vi.spyOn(functions, 'SecItemCopyMatching').mockImplementation(
                yield* answering([
                    { type: 73, kcls: '0' },
                    { type: '42', kcls: '2' },
                ]),
            );
            assertSome(yield* keychain.find({ kSecClass: 'kSecClassKey', kSecMatchLimit: 'kSecMatchLimitAll' }), [
                { kSecAttrKeyType: 'kSecAttrKeyTypeECSECPrimeRandom', kSecAttrKeyClass: 'kSecAttrKeyClassPublic' },
                { kSecAttrKeyType: 'kSecAttrKeyTypeRSA', kSecAttrKeyClass: 'kSecAttrKeyClassSymmetric' },
            ]);
        }),
    );

    suite.effect(
        'asks Security with the attribute and value names its headers define',
        Effect.fnUntraced(function* () {
            const [{ functions }, cf, keychain] = yield* Effect.all([Ffi, CoreFoundation, Keychain]);
            const searches = vi.fn<(query: ReturnType<typeof cf.readValue>) => void>();
            vi.spyOn(functions, 'SecItemCopyMatching').mockImplementation((query) => {
                searches(cf.readValue(decodePointer(query)));
                return -25_300;
            });
            assertNone(yield* keychain.find({ kSecClass: 'kSecClassKey', kSecReturnAttributes: true, kSecMatchLimit: 'kSecMatchLimitAll', kSecAttrLabel: 'demo' }));
            assert.deepStrictEqual(searches.mock.calls, [[Option.some({ class: 'keys', r_Attributes: true, m_Limit: 'm_LimitAll', labl: 'demo' })]]);
        }),
    );

    suite.effect(
        'finds nothing when Security has no such item',
        Effect.fnUntraced(function* () {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            vi.spyOn(functions, 'SecItemCopyMatching').mockImplementation(yield* answering({ labl: 'discarded' }, -25_300));
            assertNone(yield* keychain.find({ kSecClass: 'kSecClassCertificate' }));
        }),
    );

    suite.effect(
        'distinguishes failed authentication from a missing item',
        Effect.fnUntraced(function* () {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            vi.spyOn(functions, 'SecItemCopyMatching').mockImplementation(yield* answering({ labl: 'discarded' }, -25_293));
            assert.include((yield* Effect.flip(keychain.find({ kSecClass: 'kSecClassCertificate' }))).reason, { _tag: 'PermissionDenied', method: 'find', syscall: 'SecItemCopyMatching' });
        }),
    );

    suite.effect(
        'asks for no result when adding an item without a return attribute',
        Effect.fnUntraced(function* () {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            const added = vi.spyOn(functions, 'SecItemAdd').mockReturnValue(0);
            assertNone(yield* keychain.add({ kSecClass: 'kSecClassGenericPassword', kSecAttrLabel: 'created' }));
            assert.deepStrictEqual(
                added.mock.calls.map(([, result]) => result),
                [null],
            );
        }),
    );

    suite.effect.each([
        { returning: { kSecReturnAttributes: true }, raw: { class: 'genp', labl: 'created' }, expected: { kSecClass: 'kSecClassGenericPassword', kSecAttrLabel: 'created' } },
        { returning: { kSecReturnData: true }, raw: Uint8Array.of(0, 254, 9), expected: Buffer.from('00fe09', 'hex') },
        { returning: { kSecReturnPersistentRef: true }, raw: Uint8Array.of(13, 0, 127), expected: Buffer.from('0d007f', 'hex') },
    ] as const)(
        'returns the requested value for $returning',
        Effect.fnUntraced(function* ({ returning, raw, expected }) {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            vi.spyOn(functions, 'SecItemAdd').mockImplementation(yield* answering(raw));
            assertSome(yield* keychain.add({ kSecClass: 'kSecClassGenericPassword', ...returning }), expected);
        }),
    );

    suite.effect(
        'reports a duplicate item as AlreadyExists',
        Effect.fnUntraced(function* () {
            const [{ functions }, keychain] = yield* Effect.all([Ffi, Keychain]);
            vi.spyOn(functions, 'SecItemAdd').mockReturnValue(-25_299);
            assert.include((yield* Effect.flip(keychain.add({ kSecClass: 'kSecClassGenericPassword', kSecAttrLabel: 'created' }))).reason, { _tag: 'AlreadyExists', method: 'add', syscall: 'SecItemAdd' });
        }),
    );
});
