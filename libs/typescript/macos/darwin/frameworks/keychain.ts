import { Array, Context, Effect, Function, Layer, Match, Option, Predicate, Record, Result, UndefinedOr } from 'effect';
import { Ffi, ffiLayer } from '#/ffi';
import { CoreFoundation, coreFoundationLayer } from '#/frameworks/core-foundation';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = Effect.Success<ReturnType<CoreFoundation['Service']['decodePropertyList']>>;
type Attributes = { readonly [Key in keyof typeof sdk.strings.SecItem]?: keyof (typeof sdk.strings.SecItem)[Key]['values'] | Parameters<CoreFoundation['Service']['createValue']>[0] } & ({ readonly kSecAttrType?: never } | { readonly kSecAttrKeyType?: never });

// --- [SERVICES] ------------------------------------------------------------------------

class Keychain extends Context.Service<Keychain>()('@rasm/darwin/frameworks/keychain', {
    make: Effect.gen(function* () {
        const [{ functions }, cf] = yield* Effect.all([Ffi, CoreFoundation]);
        const call = (method: string, syscall: { readonly name: string }): Parameters<Ffi['Service']['failPosix']>[0] => ({ module: Keychain.key, method, syscall: syscall.name });
        const items: Record.ReadonlyRecord<string, { readonly key: string; readonly values: Record.ReadonlyRecord<string, string> }> = sdk.strings.SecItem;
        const encode = (attributes: Record.ReadonlyRecord<string, Parameters<CoreFoundation['Service']['createValue']>[0]>) =>
            Effect.flatMap(Ffi.scopedStack, (stack) =>
                Effect.fromResult(cf.createValue(Record.fromEntries(Record.values(Record.filterMap(attributes, (held, name) => Result.fromOption(Record.get(items, name), Function.constVoid).pipe(Result.map(({ key, values }) => [key, Predicate.isString(held) ? (values[held] ?? held) : held] as const))))), stack)),
            );
        const decodeItem = (value: Value, queryClass: Attributes['kSecClass']): Value =>
            Match.value(value).pipe(
                Match.when(Array.isArray<Value>, (listed) => Array.map(listed, (item) => decodeItem(item, queryClass))),
                Match.when(
                    (held: Value): held is Record.ReadonlyRecord<string, Value> => Predicate.isObject(held) && Object.getPrototypeOf(held) === Object.prototype,
                    (record) => {
                        const { kSecClass, kSecAttrKeyClass, kSecAttrType, kSecAttrKeyType } = sdk.strings.SecItem;
                        const skipped = UndefinedOr.match(record[kSecClass.key] ?? queryClass, {
                            onDefined: (held) => [kSecClass.values.kSecClassKey, kSecClass.values.kSecClassIdentity, 'kSecClassKey', 'kSecClassIdentity'].some((text) => text === held),
                            onUndefined: () => kSecAttrKeyClass.key in record || Option.exists(scalar(record[kSecAttrType.key]), (raw) => Record.some(kSecAttrKeyType.values, (text) => text === raw)),
                        })
                            ? 'kSecAttrType'
                            : 'kSecAttrKeyType';
                        return Record.fromEntries(
                            Record.collect(record, (raw, held) =>
                                Option.match(
                                    Record.findFirst(items, (entry, name) => entry.key === raw && name !== skipped),
                                    {
                                        onNone: () => [raw, held] as const,
                                        onSome: ([name, { values }]) =>
                                            [
                                                name,
                                                Record.findFirst(values, (text) => Option.contains(scalar(held), text)).pipe(
                                                    Option.map(Array.headNonEmpty),
                                                    Option.getOrElse(() => held),
                                                ),
                                            ] as const,
                                    },
                                ),
                            ),
                        );
                    },
                ),
                Match.orElse((held) => held),
            );
        const decodeResult = (attributes: Attributes) => (found: bigint) => Option.map(cf.readValue(found), (value) => decodeItem(value, attributes.kSecClass));
        return {
            find: (query: Attributes) =>
                encode(query).pipe(
                    Effect.flatMap((encoded) => cf.checkStatus(call('find', functions.SecItemCopyMatching), ({ result }) => functions.SecItemCopyMatching(encoded, result))),
                    Effect.map(decodeResult(query)),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                    Effect.scoped,
                ),
            add: (attributes: Attributes) =>
                encode(attributes).pipe(
                    Effect.flatMap((encoded) => cf.checkStatus(call('add', functions.SecItemAdd), ({ result }) => functions.SecItemAdd(encoded, [attributes.kSecReturnData, attributes.kSecReturnAttributes, attributes.kSecReturnPersistentRef].includes(true) ? result : null))),
                    Effect.map(decodeResult(attributes)),
                    Effect.scoped,
                ),
            update: (query: Attributes, attributes: Attributes) =>
                Effect.all([encode(query), encode(attributes)]).pipe(
                    Effect.flatMap(([encodedQuery, encodedAttributes]) => cf.checkStatus(call('update', functions.SecItemUpdate), () => functions.SecItemUpdate(encodedQuery, encodedAttributes))),
                    Effect.asVoid,
                    Effect.scoped,
                ),
            delete: (query: Attributes) =>
                encode(query).pipe(
                    Effect.flatMap((encoded) => cf.checkStatus(call('delete', functions.SecItemDelete), () => functions.SecItemDelete(encoded))),
                    Effect.asVoid,
                    Effect.scoped,
                ),
        };
    }),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scalar = (held: Value | undefined) => Option.map(Option.liftPredicate(held, Predicate.or(Predicate.isString, Predicate.isNumber)), String);

// --- [COMPOSITION] ---------------------------------------------------------------------

const keychainLayer = Layer.effect(Keychain, Keychain.make).pipe(Layer.provide([coreFoundationLayer, ffiLayer]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Keychain, keychainLayer };
