import { Buffer } from 'node:buffer';
import { assert, describe, it } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { Keychain } from '@rasm/darwin/keychain';
import type { PropertyList } from '@rasm/darwin/property-list';
import { sdk } from '@rasm/darwin/sdk';
import { Array, Context, Effect, Equal, Layer, Option, Record, Result, Struct } from 'effect';
import { KeyValueStore } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

type Item = Record.ReadonlyRecord<string, PropertyList>;

// --- [FIXTURES] ------------------------------------------------------------------------

const SERVICE = 'org.example.demo';
const { errSecAuthFailed, errSecDuplicateItem, errSecItemNotFound, errSecSuccess } = sdk.enumerations.OSStatus;

const fixture = Effect.fnUntraced(function* (initial: readonly Item[] = [], refusal?: number) {
    const heap = new Map<bigint, PropertyList>();
    const retain = (value: PropertyList) => {
        const pointer = BigInt(heap.size + 1);
        heap.set(pointer, value);
        return pointer;
    };
    const readPropertyList = (pointer: bigint) => Option.fromNullishOr(heap.get(pointer));
    const items = new Set(initial);
    const read = (pointer: bigint) => readPropertyList(pointer).pipe(Option.filter(Ffi.isDictionary), Option.getOrThrow);
    const matches = (criteria: Item) => [...items].filter((item) => Record.every(criteria, (value, key) => Equal.equals(item[key], value)));
    const answer = (value: PropertyList, result: BigUint64Array) => {
        result.set([retain(value)]);
        return errSecSuccess;
    };
    const keychain = yield* Keychain.make({
        createValue: (value) => Result.succeed(retain(value)),
        readPropertyList,
        checkStatus: (call, run) =>
            Effect.suspend(() => {
                const result = new BigUint64Array(1);
                const status = run({ result, error: new BigUint64Array(1) });
                return status === errSecSuccess ? Effect.succeed(result[0] ?? 0n) : Effect.fail(Ffi.statusError(sdk.enumerations.OSStatus, status, call));
            }),
        functions: {
            SecItemCopyMatching(query, result) {
                const { m_Limit, r_Data, r_Attributes, ...criteria } = read(query);
                assert.strictEqual(r_Attributes, true);
                const attributes = (item: Item) => (r_Data === true ? item : Struct.omit(item, ['v_Data']));
                return refusal ?? Array.match(matches(criteria), { onEmpty: () => errSecItemNotFound, onNonEmpty: (found) => answer(m_Limit === 'm_LimitAll' ? found.map(attributes) : attributes(found[0]), result) });
            },
            SecItemAdd(attributes, result) {
                const { r_Attributes, ...item } = read(attributes);
                assert.strictEqual(r_Attributes, true);
                const existing = matches(Struct.pick(item, ['class', 'svce', 'acct', 'agrp']));
                return Array.match(existing, {
                    onNonEmpty: () => errSecDuplicateItem,
                    onEmpty: () => {
                        items.add(item);
                        return answer(item, result);
                    },
                });
            },
            SecItemUpdate(query, changed) {
                const found = matches(read(query));
                const values = read(changed);
                found.forEach((item) => {
                    items.delete(item);
                    items.add({ ...item, ...values });
                });
                return found.length === 0 ? errSecItemNotFound : errSecSuccess;
            },
            SecItemDelete(query) {
                const found = matches(Struct.omit(read(query), ['m_Limit']));
                found.forEach((item) => {
                    items.delete(item);
                });
                return found.length === 0 ? errSecItemNotFound : errSecSuccess;
            },
        },
    });
    return { keychain, items, store: (attributes?: typeof Keychain.Attributes.Type) => Layer.build(Keychain.layerKeyValueStore(SERVICE, attributes)).pipe(Effect.provideService(Keychain, keychain), Effect.map(Context.get(KeyValueStore.KeyValueStore))) };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('Keychain', () => {
    it.effect.each([
        { name: 'a generic password type equal to a key algorithm as a type', raw: { class: 'genp', type: 42, labl: 'account metadata', unmapped: false }, expected: { kSecClass: 'kSecClassGenericPassword', kSecAttrType: 42, kSecAttrLabel: 'account metadata', unmapped: false } },
        { name: 'a key type as its algorithm', raw: { class: 'keys', type: '42', kcls: 0, labl: 'public metadata' }, expected: { kSecClass: 'kSecClassKey', kSecAttrKeyType: 'kSecAttrKeyTypeRSA', kSecAttrKeyClass: 'kSecAttrKeyClassPublic', kSecAttrLabel: 'public metadata' } },
        { name: 'the unknown algorithm of an item stating a key class but no class', raw: { type: '987', kcls: '0' }, expected: { kSecAttrKeyType: '987', kSecAttrKeyClass: 'kSecAttrKeyClassPublic' } },
    ] as const)(
        'reads $name',
        Effect.fnUntraced(function* ({ raw, expected }) {
            const { keychain } = yield* fixture([raw]);
            assert.deepStrictEqual(yield* keychain.find({}), [expected]);
        }),
    );

    it.effect(
        'lists every item a query matches, and tells one it finds without its data from none',
        Effect.fnUntraced(function* () {
            const { keychain } = yield* fixture([
                { class: 'genp', acct: 'first', labl: 'demo' },
                { class: 'genp', acct: 'second', labl: 'demo', v_Data: Uint8Array.of(0, 254, 9) },
            ]);
            const accounts = (query: Parameters<typeof keychain.find>[0]) => Effect.map(keychain.find(query), Array.map(Struct.pick(['kSecAttrAccount', 'kSecValueData'])));
            assert.deepStrictEqual(yield* accounts({ kSecAttrLabel: 'demo', kSecMatchLimit: 'kSecMatchLimitAll' }), [{ kSecAttrAccount: 'first' }, { kSecAttrAccount: 'second' }]);
            assert.deepStrictEqual(yield* accounts({ kSecAttrAccount: 'second', kSecReturnData: true }), [{ kSecAttrAccount: 'second', kSecValueData: Uint8Array.of(0, 254, 9) }]);
            assert.deepStrictEqual(yield* accounts({ kSecAttrLabel: 'absent' }), []);
        }),
    );

    it.effect(
        'asks Security with the names its headers define, and with any text a caller chose',
        Effect.fnUntraced(function* () {
            const { keychain } = yield* fixture([
                { class: 'keys', labl: 'constructor' },
                { class: 'genp', labl: 'constructor' },
                { class: 'keys', labl: 'other' },
            ]);
            const query = { kSecClass: 'kSecClassKey', kSecAttrLabel: 'constructor' };
            assert.deepStrictEqual(yield* keychain.find(query), [query]);
        }),
    );

    it.effect(
        'distinguishes failed authentication from a missing item',
        Effect.fnUntraced(function* () {
            const { keychain } = yield* fixture([], errSecAuthFailed);
            assert.include((yield* Effect.flip(keychain.find({ kSecClass: 'kSecClassCertificate' }))).reason, { _tag: 'PermissionDenied', method: 'find', syscall: 'SecItemCopyMatching' });
        }),
    );

    it.effect(
        'answers the item it added and reports a second one as AlreadyExists',
        Effect.fnUntraced(function* () {
            const { keychain, items } = yield* fixture();
            const item = { kSecClass: 'kSecClassGenericPassword', kSecAttrService: SERVICE, kSecAttrAccount: 'first', kSecValueData: Uint8Array.of(7) };
            assert.deepStrictEqual(yield* keychain.add(item), item);
            assert.include((yield* Effect.flip(keychain.add({ ...item, kSecValueData: Uint8Array.of(8) }))).reason, { _tag: 'AlreadyExists', method: 'add', syscall: 'SecItemAdd' });
            assert.deepStrictEqual([...items], [{ class: 'genp', svce: SERVICE, acct: 'first', v_Data: Uint8Array.of(7) }]);
        }),
    );

    it.effect(
        'holds a store of generic passwords, one account of its service for each key',
        Effect.fnUntraced(function* () {
            const peer = yield* fixture([
                { class: 'genp', svce: 'org.example.other', acct: 'first' },
                { class: 'genp', svce: SERVICE },
            ]);
            const store = yield* peer.store();
            assert.deepStrictEqual([yield* store.get('first'), yield* store.size], [undefined, 0]);
            yield* store.set('first', 'first');
            yield* store.set('first', 'pässword');
            yield* store.set('constructor', Uint8Array.of(0, 255));
            assert.strictEqual(yield* store.get('first'), 'pässword');
            assert.deepStrictEqual(yield* store.getUint8Array('constructor'), Uint8Array.of(0, 255));
            assert.sameMembers([...(yield* store.keys)], ['first', 'constructor']);
            yield* store.remove('first');
            yield* store.remove('first');
            assert.deepStrictEqual([yield* store.get('first'), yield* store.keys], [undefined, ['constructor']]);
            yield* store.set('second', 'second');
            yield* store.clear;
            assert.deepStrictEqual([...peer.items], [{ class: 'genp', svce: 'org.example.other', acct: 'first' }]);
        }),
    );

    it.effect(
        'keeps a store in the access group its program shares',
        Effect.fnUntraced(function* () {
            const peer = yield* fixture();
            const store = yield* peer.store({ kSecAttrAccessGroup: 'TEAM.shared', kSecUseDataProtectionKeychain: true });
            yield* store.set('first', 'first');
            assert.deepStrictEqual([...peer.items], [{ class: 'genp', svce: SERVICE, acct: 'first', agrp: 'TEAM.shared', nleg: true, v_Data: Buffer.from('first') }]);
        }),
    );

    it.effect(
        'fails a store whose keychain refuses it, naming the key',
        Effect.fnUntraced(function* () {
            const peer = yield* fixture([], errSecAuthFailed);
            const store = yield* peer.store();
            assert.include(yield* Effect.flip(store.get('first')), { _tag: 'KeyValueStoreError', method: 'get', key: 'first' });
        }),
    );
});
