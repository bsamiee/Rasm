import { Buffer } from 'node:buffer';
import { Array, Context, Effect, Layer, Option, type PlatformError, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { Ffi } from '#/ffi';
import { PropertyList } from '#/property-list';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { kSecAttrKeyClass } = sdk.strings.SecItem;
const SECURITY: Record.ReadonlyRecord<string, { readonly key: string; readonly values: Record.ReadonlyRecord<string, string> }> = sdk.strings.SecItem;

// --- [TYPES] ---------------------------------------------------------------------------

const ATTRIBUTES = Struct.Record(Struct.keys(sdk.strings.SecItem), Schema.optionalKey(PropertyList));
const Attributes = Schema.Union([Schema.Struct({ ...ATTRIBUTES, kSecAttrType: Schema.optionalKey(Schema.Never) }), Schema.Struct({ ...ATTRIBUTES, kSecAttrKeyType: Schema.optionalKey(Schema.Never) })]);
type Attributes = typeof Attributes.Type;
type Item = { readonly [Name in keyof typeof ATTRIBUTES]?: PropertyList } & Record.ReadonlyRecord<string, PropertyList>;

class Keychain extends Context.Service<Keychain>()('@rasm/darwin/keychain', {
    make: ({
        functions,
        createValue,
        readPropertyList,
        checkStatus,
    }: Pick<typeof Ffi.Service, 'createValue' | 'readPropertyList' | 'checkStatus'> & {
        readonly functions: { readonly SecItemCopyMatching: (query: bigint, result: BigUint64Array) => number; readonly SecItemAdd: (attributes: bigint, result: BigUint64Array) => number; readonly SecItemUpdate: (query: bigint, changes: bigint) => number; readonly SecItemDelete: (query: bigint) => number };
    }) =>
        Effect.sync(() => {
            const module: string = Keychain.key;
            const call = Ffi.describeCall(module);
            const encode = (attributes: Attributes) => Effect.flatMap(Ffi.scopedStack, (stack) => Effect.fromResult(createValue(Record.mapEntries(attributes, toSecurity), stack)));
            const items = Effect.fnUntraced(function* (method: 'find' | 'add', attributes: Attributes) {
                const encoded = yield* encode({ ...attributes, kSecReturnAttributes: true });
                const operation = method === 'find' ? functions.SecItemCopyMatching : functions.SecItemAdd;
                const called = call(method, operation);
                const pointer = yield* checkStatus(called, ({ result }) => operation(encoded, result));
                return yield* readPropertyList(pointer).pipe(
                    Option.flatMap((value) => Option.all(Array.ensure(value).map((item) => Option.map(Option.liftPredicate(item, Ffi.isDictionary), fromSecurity)))),
                    Effect.fromOption(() => Ffi.invalidError(called, 'expected keychain item attributes')),
                );
            }, Effect.scoped);
            return {
                find: (query: Attributes) => items('find', query).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<Item>()))),
                add: (attributes: Attributes) => items('add', attributes).pipe(Effect.flatMap((added) => Effect.fromOption(Array.head(added), () => Ffi.invalidError(call('add', functions.SecItemAdd), 'returned no attributes of the item')))),
                update: (query: Attributes, attributes: Attributes) =>
                    Effect.all([encode(query), encode(attributes)]).pipe(
                        Effect.flatMap(([encodedQuery, encodedAttributes]) => checkStatus(call('update', functions.SecItemUpdate), () => functions.SecItemUpdate(encodedQuery, encodedAttributes))),
                        Effect.asVoid,
                        Effect.scoped,
                    ),
                delete: (query: Attributes) =>
                    encode(query).pipe(
                        Effect.flatMap((encoded) => checkStatus(call('delete', functions.SecItemDelete), () => functions.SecItemDelete(encoded))),
                        Effect.asVoid,
                        Effect.scoped,
                    ),
            };
        }),
}) {
    static readonly Attributes = Attributes;

    static readonly layerNoDeps = Layer.effect(this, Ffi.use(this.make));
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Ffi.layer));

    static readonly layerKeyValueStore = (service: string, attributes: Attributes = {}) =>
        Layer.effect(
            KeyValueStore.KeyValueStore,
            Keychain.useSync((keychain) => {
                const item = { ...attributes, kSecClass: 'kSecClassGenericPassword', kSecAttrService: service };
                const account = (key: string) => ({ ...item, kSecAttrAccount: key });
                const all = { ...item, kSecMatchLimit: 'kSecMatchLimitAll' };
                const failed = (method: string, key?: string) => Effect.mapError((cause: PlatformError.PlatformError) => new KeyValueStore.KeyValueStoreError({ message: `${method} ${service}: ${cause.message}`, method, cause, ...(key !== undefined && { key }) }));
                const remove = (query: Attributes) => keychain.delete(query).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
                const read = (key: string) =>
                    keychain.find({ ...account(key), kSecReturnData: true }).pipe(
                        Effect.map((items) => items.values().map(Struct.get('kSecValueData')).find(Predicate.isUint8Array)),
                        failed('get', key),
                    );
                const keys = keychain.find(all).pipe(
                    Effect.map((items) => items.map(Struct.get('kSecAttrAccount')).filter(Predicate.isString)),
                    failed('keys'),
                );
                return KeyValueStore.make({
                    get: (key) =>
                        Effect.map(
                            read(key),
                            UndefinedOr.map((data) => Buffer.from(data).toString('utf-8')),
                        ),
                    getUint8Array: read,
                    set: (key, value) => {
                        const kSecValueData = Predicate.isString(value) ? Buffer.from(value) : value;
                        const query = account(key);
                        const update = keychain.update(query, { kSecValueData });
                        return update.pipe(
                            Effect.catchReason('PlatformError', 'NotFound', () =>
                                keychain.add({ ...query, kSecValueData }).pipe(
                                    Effect.asVoid,
                                    Effect.catchReason('PlatformError', 'AlreadyExists', () => update),
                                ),
                            ),
                            failed('set', key),
                        );
                    },
                    remove: (key) => remove(account(key)).pipe(failed('remove', key)),
                    clear: remove(all).pipe(failed('clear')),
                    size: Effect.map(keys, Array.length),
                    keys,
                });
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSecurity = (attribute: PropertyList, name: string): [string, PropertyList] => Option.match(Record.get(SECURITY, name), { onNone: () => [name, attribute], onSome: ({ key, values }) => [key, Predicate.isString(attribute) ? Option.getOrElse(Record.get(values, attribute), () => attribute) : attribute] });

const namesWithout = (skipped: keyof typeof ATTRIBUTES): ReadonlyMap<string, { readonly name: string; readonly values: ReadonlyMap<string, string> }> =>
    new Map(
        Record.toEntries(SECURITY)
            .filter(([name]) => name !== skipped)
            .map(([name, { key, values }]) => [key, { name, values: new Map(Record.toEntries(values).map(([value, text]) => [text, value])) }]),
    );

const NAMES_OF_KEYS = namesWithout('kSecAttrType');
const NAMES = namesWithout('kSecAttrKeyType');

const fromSecurity = (item: Record.ReadonlyRecord<string, PropertyList>): Item => {
    const names = kSecAttrKeyClass.key in item ? NAMES_OF_KEYS : NAMES;
    return Record.mapEntries(item, (attribute, raw) => UndefinedOr.match(names.get(raw), { onUndefined: () => [raw, attribute], onDefined: ({ name, values }) => [name, Predicate.isString(attribute) || Predicate.isNumber(attribute) ? (values.get(String(attribute)) ?? attribute) : attribute] }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Keychain };
