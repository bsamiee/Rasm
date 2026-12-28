import { Buffer } from 'node:buffer';
import { Array, Context, Effect, Layer, Option, type PlatformError, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { Ffi } from '#/ffi';
import { PropertyList } from '#/property-list';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { kSecAttrKeyClass } = sdk.strings.SecItem;
const SECURITY: Record.ReadonlyRecord<string, { readonly key: string; readonly values: Record.ReadonlyRecord<string, string> }> = sdk.strings.SecItem;
const ATTRIBUTES = Struct.Record(Struct.keys(sdk.strings.SecItem), Schema.optionalKey(PropertyList));

// --- [TYPES] ---------------------------------------------------------------------------

const Attributes = Schema.Union([Schema.Struct({ ...ATTRIBUTES, kSecAttrType: Schema.optionalKey(Schema.Never) }), Schema.Struct({ ...ATTRIBUTES, kSecAttrKeyType: Schema.optionalKey(Schema.Never) })]);
type Attributes = typeof Attributes.Type;
type Item = { readonly [Name in keyof typeof ATTRIBUTES]?: PropertyList } & Record.ReadonlyRecord<string, PropertyList>;

class Keychain extends Context.Service<Keychain>()('@rasm/darwin/keychain', {
    make: Effect.gen(function* () {
        const { functions, createValue, readPropertyList, checkStatus } = yield* Ffi;
        const module: string = Keychain.key;
        const call = Ffi.describeCall(module);
        const encode = (attributes: Attributes) => Effect.flatMap(Ffi.scopedStack, (stack) => Effect.fromResult(createValue(Record.mapEntries(attributes, toSecurity), stack)));
        const readItems = (called: ReturnType<typeof call>) => (result: bigint) =>
            readPropertyList(result).pipe(
                Option.flatMap((value) => Option.all(Array.ensure(value).map((item) => Option.map(Option.liftPredicate(item, Ffi.isDictionary), fromSecurity)))),
                Effect.fromOption(() => Ffi.invalidError(called, 'expected keychain item attributes')),
            );
        const find = call('find', functions.SecItemCopyMatching);
        return {
            find: (query: Attributes) =>
                encode({ ...query, kSecReturnAttributes: true }).pipe(
                    Effect.flatMap((encoded) => checkStatus(find, ({ result }) => functions.SecItemCopyMatching(encoded, result))),
                    Effect.flatMap(readItems(find)),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<Item>())),
                    Effect.scoped,
                ),
            add: (attributes: Attributes) => {
                const called = call('add', functions.SecItemAdd);
                return encode({ ...attributes, kSecReturnAttributes: true }).pipe(
                    Effect.flatMap((encoded) => checkStatus(called, ({ result }) => functions.SecItemAdd(encoded, result))),
                    Effect.flatMap(readItems(called)),
                    Effect.flatMap((added) => Effect.fromOption(Array.head(added), () => Ffi.invalidError(called, 'returned no attributes of the item'))),
                    Effect.scoped,
                );
            },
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
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Ffi.layer));
    static readonly layerKeyValueStore = (service: string, attributes: Attributes = {}) =>
        Layer.effect(
            KeyValueStore.KeyValueStore,
            Keychain.useSync((keychain) => {
                const item = { ...attributes, kSecClass: 'kSecClassGenericPassword', kSecAttrService: service };
                const failed = (method: string, key?: string) => Effect.mapError((cause: PlatformError.PlatformError) => new KeyValueStore.KeyValueStoreError({ message: `${method} ${service}: ${cause.message}`, method, cause, ...(key !== undefined && { key }) }));
                const remove = (query: Attributes) => keychain.delete(query).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
                const read = (key: string) =>
                    keychain.find({ ...item, kSecAttrAccount: key, kSecReturnData: true }).pipe(
                        Effect.map((items) => items.map(Struct.get('kSecValueData')).find(Predicate.isUint8Array)),
                        failed('get', key),
                    );
                const keys = keychain.find({ ...item, kSecMatchLimit: 'kSecMatchLimitAll' }).pipe(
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
                        const query = { ...item, kSecAttrAccount: key };
                        const update = keychain.update(query, { kSecValueData });
                        return update.pipe(
                            Effect.catchReason('PlatformError', 'NotFound', () => keychain.add({ ...query, kSecValueData }).pipe(Effect.asVoid, Effect.catchReason('PlatformError', 'AlreadyExists', () => update))),
                            failed('set', key),
                        );
                    },
                    remove: (key) => remove({ ...item, kSecAttrAccount: key }).pipe(failed('remove', key)),
                    clear: remove({ ...item, kSecMatchLimit: 'kSecMatchLimitAll' }).pipe(failed('clear')),
                    size: Effect.map(keys, Array.length),
                    keys,
                });
            }),
        ).pipe(Layer.provide(Keychain.layer));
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
    return Record.mapEntries(item, (attribute, raw) =>
        UndefinedOr.match(names.get(raw), {
            onUndefined: () => [raw, attribute],
            onDefined: ({ name, values }) => [
                name,
                Option.getOrElse(
                    Option.flatMapNullishOr(Option.liftPredicate(attribute, Predicate.or(Predicate.isString, Predicate.isNumber)), (scalar) => values.get(`${scalar}`)),
                    () => attribute,
                ),
            ],
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Keychain };
