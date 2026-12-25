import { Buffer } from 'node:buffer';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { Keychain } from '@rasm/darwin/keychain';
import type { PropertyList } from '@rasm/darwin/property-list';
import { Array, Context, Effect, Equal, Layer, Option, Record, Result, Schema, Struct } from 'effect';
import { KeyValueStore } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePointer = Schema.decodeUnknownSync(Schema.BigInt);

// --- [FIXTURES] ------------------------------------------------------------------------

const SERVICE = 'org.example.demo';

const holding = Effect.fnUntraced(function* (...given: readonly Record.ReadonlyRecord<string, PropertyList>[]) {
    const [{ functions, createValue, readPropertyList }, keychain] = yield* Effect.all([Ffi, Keychain]);
    const items = new Set(given);
    const read = (ref: unknown) => readPropertyList(decodePointer(ref)).pipe(Option.filter(Ffi.isDictionary), Option.getOrThrow);
    const matching = (query: unknown) => {
        const { m_Limit, r_Data, ...asked } = read(query);
        const criteria = Record.filter(asked, (_, key) => !/^(?:[mru]_|nleg$)/v.test(key));
        const found = [...items].filter((item) => Record.every(criteria, (value, key) => Equal.equals(item[key], value)));
        return { found: m_Limit === 'm_LimitAll' ? found : found.slice(0, 1), isList: m_Limit === 'm_LimitAll', shown: (item: Record.ReadonlyRecord<string, PropertyList>) => (r_Data === true ? item : Struct.omit(item, ['v_Data'])) };
    };
    const answer = (value: PropertyList, result: unknown) => {
        using stack = new DisposableStack();
        assertInstanceOf(result, BigUint64Array);
        result.set([functions.CFRetain(Result.getOrThrow(createValue(value, stack)))]);
        return 0;
    };
    const searched = vi.fn<(query: ReturnType<typeof read>) => void>();
    vi.spyOn(functions, 'SecItemCopyMatching').mockImplementation((query, result) => {
        searched(read(query));
        const { found, isList, shown } = matching(query);
        return Array.match(found, { onEmpty: () => -25_300, onNonEmpty: ([first]) => answer(isList ? found.map(shown) : shown(first), result) });
    });
    vi.spyOn(functions, 'SecItemAdd').mockImplementation((attributes, result) => {
        const { r_Attributes: _, ...item } = read(attributes);
        const isHeld = [...items].some((held) => held['svce'] === item['svce'] && held['acct'] === item['acct']);
        items.add(item);
        return isHeld ? -25_299 : answer(item, result);
    });
    vi.spyOn(functions, 'SecItemUpdate').mockImplementation((query, changed) => {
        const { found } = matching(query);
        found.forEach((item) => {
            items.delete(item);
            items.add({ ...item, ...read(changed) });
        });
        return found.length === 0 ? -25_300 : 0;
    });
    vi.spyOn(functions, 'SecItemDelete').mockImplementation((query) => {
        const { found } = matching(query);
        found.forEach((item) => {
            items.delete(item);
        });
        return found.length === 0 ? -25_300 : 0;
    });
    return { functions, keychain, items, searched };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.mergeAll(Keychain.layer, Ffi.layer))('Keychain', (suite) => {
    suite.effect.each([
        { name: 'a generic password type equal to a key algorithm as a type', raw: { class: 'genp', type: 42, labl: 'account metadata', unmapped: false }, expected: { kSecClass: 'kSecClassGenericPassword', kSecAttrType: 42, kSecAttrLabel: 'account metadata', unmapped: false } },
        { name: 'a key type as its algorithm', raw: { class: 'keys', type: '42', kcls: 0, labl: 'public metadata' }, expected: { kSecClass: 'kSecClassKey', kSecAttrKeyType: 'kSecAttrKeyTypeRSA', kSecAttrKeyClass: 'kSecAttrKeyClassPublic', kSecAttrLabel: 'public metadata' } },
        { name: 'the unknown algorithm of an item stating a key class but no class', raw: { type: '987', kcls: '0' }, expected: { kSecAttrKeyType: '987', kSecAttrKeyClass: 'kSecAttrKeyClassPublic' } },
    ] as const)(
        'reads $name',
        Effect.fnUntraced(function* ({ raw, expected }) {
            const { keychain } = yield* holding(raw);
            assert.deepStrictEqual(yield* keychain.find({}), [expected]);
        }),
    );

    suite.effect(
        'lists every item a query matches, and tells one it finds without its data from none',
        Effect.fnUntraced(function* () {
            const { keychain } = yield* holding({ class: 'genp', acct: 'first', labl: 'demo' }, { class: 'genp', acct: 'second', labl: 'demo', v_Data: Uint8Array.of(0, 254, 9) });
            const accounts = (query: Parameters<typeof keychain.find>[0]) => Effect.map(keychain.find(query), Array.map(Struct.pick(['kSecAttrAccount', 'kSecValueData'])));
            assert.deepStrictEqual(yield* accounts({ kSecAttrLabel: 'demo', kSecMatchLimit: 'kSecMatchLimitAll' }), [{ kSecAttrAccount: 'first' }, { kSecAttrAccount: 'second' }]);
            assert.deepStrictEqual(yield* accounts({ kSecAttrAccount: 'second', kSecReturnData: true }), [{ kSecAttrAccount: 'second', kSecValueData: Buffer.from([0, 254, 9]) }]);
            assert.deepStrictEqual(yield* accounts({ kSecAttrLabel: 'absent' }), []);
        }),
    );

    suite.effect(
        'asks Security with the names its headers define, and with any text a caller chose',
        Effect.fnUntraced(function* () {
            const { keychain, searched } = yield* holding();
            yield* keychain.find({ kSecClass: 'kSecClassKey', kSecMatchLimit: 'kSecMatchLimitAll', kSecAttrLabel: 'constructor' });
            assert.deepStrictEqual(searched.mock.calls, [[{ class: 'keys', r_Attributes: true, m_Limit: 'm_LimitAll', labl: 'constructor' }]]);
        }),
    );

    suite.effect(
        'distinguishes failed authentication from a missing item',
        Effect.fnUntraced(function* () {
            const { functions, keychain } = yield* holding();
            vi.spyOn(functions, 'SecItemCopyMatching').mockReturnValue(-25_293);
            assert.include((yield* Effect.flip(keychain.find({ kSecClass: 'kSecClassCertificate' }))).reason, { _tag: 'PermissionDenied', method: 'find', syscall: 'SecItemCopyMatching' });
        }),
    );

    suite.effect(
        'answers the item it added and reports a second one as AlreadyExists',
        Effect.fnUntraced(function* () {
            const { keychain } = yield* holding();
            const item = { kSecClass: 'kSecClassGenericPassword', kSecAttrService: SERVICE, kSecAttrAccount: 'github', kSecValueData: Uint8Array.of(7) };
            assert.deepStrictEqual(yield* keychain.add(item), { ...item, kSecValueData: Buffer.from([7]) });
            assert.include((yield* Effect.flip(keychain.add(item))).reason, { _tag: 'AlreadyExists', method: 'add', syscall: 'SecItemAdd' });
        }),
    );

    suite.effect(
        'holds a store of generic passwords, one account of its service for each key',
        Effect.fnUntraced(function* () {
            const { items } = yield* holding({ class: 'genp', svce: 'org.example.other', acct: 'github' }, { class: 'genp', svce: SERVICE });
            const store = Context.get(yield* Layer.build(Keychain.layerKeyValueStore(SERVICE)), KeyValueStore.KeyValueStore);
            assert.deepStrictEqual([yield* store.get('github'), yield* store.size], [undefined, 0]);
            yield* store.set('github', 'first');
            yield* store.set('github', 'pässword');
            yield* store.set('constructor', Uint8Array.of(0, 255));
            assert.strictEqual(yield* store.get('github'), 'pässword');
            assert.deepStrictEqual(yield* store.getUint8Array('constructor'), Buffer.from([0, 255]));
            assert.sameMembers([...(yield* store.keys)], ['github', 'constructor']);
            yield* store.remove('github');
            yield* store.remove('github');
            assert.deepStrictEqual([yield* store.get('github'), yield* store.keys], [undefined, ['constructor']]);
            yield* store.set('second', 'second');
            yield* store.clear;
            assert.deepStrictEqual([...items], [{ class: 'genp', svce: 'org.example.other', acct: 'github' }]);
        }),
    );

    suite.effect(
        'keeps a store in the access group its program shares',
        Effect.fnUntraced(function* () {
            const { items } = yield* holding();
            const store = Context.get(yield* Layer.build(Keychain.layerKeyValueStore(SERVICE, { kSecAttrAccessGroup: 'TEAM.shared', kSecUseDataProtectionKeychain: true })), KeyValueStore.KeyValueStore);
            yield* store.set('github', 'first');
            assert.deepStrictEqual([...items], [{ class: 'genp', svce: SERVICE, acct: 'github', agrp: 'TEAM.shared', nleg: true, v_Data: Buffer.from('first') }]);
        }),
    );

    suite.effect(
        'fails a store whose keychain refuses it, naming the key',
        Effect.fnUntraced(function* () {
            const { functions } = yield* holding();
            vi.spyOn(functions, 'SecItemCopyMatching').mockReturnValue(-25_293);
            const store = Context.get(yield* Layer.build(Keychain.layerKeyValueStore(SERVICE)), KeyValueStore.KeyValueStore);
            assert.include(yield* Effect.flip(store.get('github')), { _tag: 'KeyValueStoreError', method: 'get', key: 'github' });
        }),
    );
});
