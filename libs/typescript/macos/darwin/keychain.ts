import { Array, Context, Effect, Layer, Option, Predicate, Record, Result } from 'effect';
import { CoreFoundation } from '#/core-foundation';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type PropertyList = Parameters<CoreFoundation['Service']['createValue']>[0];
type Value = Effect.Success<ReturnType<CoreFoundation['Service']['decodePropertyList']>>;
type Attributes = { readonly [Key in keyof typeof sdk.strings.SecItem]?: keyof (typeof sdk.strings.SecItem)[Key]['values'] | PropertyList } & ({ readonly kSecAttrType?: never } | { readonly kSecAttrKeyType?: never });

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEC_CLASS = sdk.strings.SecItem.kSecClass;
const TYPE_RAW_KEY = sdk.strings.SecItem.kSecAttrType.key;
const KEY_CLASS_RAW_KEY = sdk.strings.SecItem.kSecAttrKeyClass.key;
const ITEM_KEYS = Record.map(sdk.strings.SecItem, ({ key, values }) => {
    const entries = Object.entries<string>(values);
    return { value: key, encoded: new Map(entries), decoded: new Map(Array.map(entries, ([name, text]) => [text, name] as const)) };
});
const ENCODED_KEYS: ReadonlyMap<string, { readonly value: string; readonly encoded: ReadonlyMap<string, string> }> = new Map(Record.toEntries(ITEM_KEYS));
const ATTR_TYPE_ENTRY = { key: 'kSecAttrType', decoded: ITEM_KEYS.kSecAttrType.decoded } as const;
const KEY_TYPE_ENTRY = { key: 'kSecAttrKeyType', decoded: ITEM_KEYS.kSecAttrKeyType.decoded } as const;
const NAMED_KEYS: ReadonlyMap<string, { readonly key: keyof typeof ITEM_KEYS; readonly decoded: ReadonlyMap<string, string> }> = new Map(Array.filterMap(Record.toEntries(ITEM_KEYS), ([key, { value, decoded }]) => (value === TYPE_RAW_KEY ? Result.failVoid : Result.succeed([value, { key, decoded }] as const))));

// --- [SERVICES] ------------------------------------------------------------------------

class Keychain extends Context.Service<Keychain>()('@rasm/darwin/keychain', {
    make: Effect.gen(function* () {
        const [{ native, failSecurity }, cf] = yield* Effect.all([Ffi, CoreFoundation]);
        const { errSecSuccess, errSecItemNotFound } = sdk.constants;
        const fail = (method: string, syscall: string, status: number) => failSecurity({ module: Keychain.key, method, syscall }, status);
        const encode = (attributes: Attributes, stack: DisposableStack) => cf.createValue(encodeAttributes(attributes), stack);
        const decodeResult = (ref: bigint, keyClass: boolean) => (ref === 0n ? Option.none<Value>() : Option.map(cf.readValue(ref), (value) => decodeItem(value, keyClass)));
        return {
            copyMatching: (query: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const encoded = encode(query, stack);
                    if (Result.isFailure(encoded)) {
                        return encoded.failure;
                    }
                    const result = new BigUint64Array(1);
                    const status = native.SecItemCopyMatching(encoded.success, result);
                    const [found = 0n] = result;
                    const adopted = found === 0n ? 0n : stack.adopt(found, native.CFRelease);
                    if (status === errSecSuccess) {
                        return Effect.succeed(decodeResult(adopted, expectsKeyClass(query)));
                    }
                    return status === errSecItemNotFound ? Effect.succeedNone : fail('copyMatching', 'SecItemCopyMatching', status);
                }),
            add: (attributes: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const encoded = encode(attributes, stack);
                    if (Result.isFailure(encoded)) {
                        return encoded.failure;
                    }
                    const wantsResult = attributes.kSecReturnData === true || attributes.kSecReturnAttributes === true || attributes.kSecReturnPersistentRef === true;
                    const result = wantsResult ? new BigUint64Array(1) : null;
                    const status = native.SecItemAdd(encoded.success, result);
                    const added = result?.[0] ?? 0n;
                    const adopted = added === 0n ? 0n : stack.adopt(added, native.CFRelease);
                    return status === errSecSuccess ? Effect.succeed(decodeResult(adopted, expectsKeyClass(attributes))) : fail('add', 'SecItemAdd', status);
                }),
            update: (query: Attributes, attributes: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const encodedQuery = encode(query, stack);
                    if (Result.isFailure(encodedQuery)) {
                        return encodedQuery.failure;
                    }
                    const encodedAttributes = encode(attributes, stack);
                    if (Result.isFailure(encodedAttributes)) {
                        return encodedAttributes.failure;
                    }
                    const status = native.SecItemUpdate(encodedQuery.success, encodedAttributes.success);
                    return status === errSecSuccess ? Effect.void : fail('update', 'SecItemUpdate', status);
                }),
            delete: (query: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const encoded = encode(query, stack);
                    if (Result.isFailure(encoded)) {
                        return encoded.failure;
                    }
                    const status = native.SecItemDelete(encoded.success);
                    return status === errSecSuccess ? Effect.void : fail('delete', 'SecItemDelete', status);
                }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPlainRecord = (value: Value): value is Record.ReadonlyRecord<string, Value> => Predicate.isObject(value) && Object.getPrototypeOf(value) === Object.prototype;
const expectsKeyClass = (attributes: Attributes) => attributes.kSecClass === 'kSecClassKey' || attributes.kSecClass === 'kSecClassIdentity' || attributes.kSecClass === SEC_CLASS.values.kSecClassKey || attributes.kSecClass === SEC_CLASS.values.kSecClassIdentity;
const isKeyItem = (value: Record.ReadonlyRecord<string, Value>, keyClass: boolean) => {
    const rawClass = value[SEC_CLASS.key];
    if (rawClass !== undefined) {
        return rawClass === SEC_CLASS.values.kSecClassKey || rawClass === SEC_CLASS.values.kSecClassIdentity;
    }
    if (keyClass || KEY_CLASS_RAW_KEY in value) {
        return true;
    }
    const rawType = value[TYPE_RAW_KEY];
    return (Predicate.isString(rawType) || Predicate.isNumber(rawType)) && KEY_TYPE_ENTRY.decoded.has(String(rawType));
};
const encodeAttributes = (attributes: Attributes): Record.ReadonlyRecord<string, PropertyList> =>
    Record.fromEntries(
        Array.filterMap(Object.entries<PropertyList | undefined>(attributes), ([key, held]) => {
            const spec = ENCODED_KEYS.get(key);
            if (held === undefined || spec === undefined) {
                return Result.failVoid;
            }
            return Result.succeed([spec.value, Predicate.isString(held) ? (spec.encoded.get(held) ?? held) : held] as const);
        }),
    );
const decodeItem = (value: Value, keyClass: boolean): Value => {
    if (Array.isArray<Value>(value)) {
        return Array.map(value, (element) => decodeItem(element, keyClass));
    }
    if (!isPlainRecord(value)) {
        return value;
    }
    const typeEntry = isKeyItem(value, keyClass) ? KEY_TYPE_ENTRY : ATTR_TYPE_ENTRY;
    return Record.fromEntries(
        Record.collect(value, (raw, held) => {
            const entry = raw === TYPE_RAW_KEY ? typeEntry : NAMED_KEYS.get(raw);
            if (entry === undefined) {
                return [raw, held];
            }
            return [entry.key, Predicate.isString(held) || Predicate.isNumber(held) ? (entry.decoded.get(String(held)) ?? held) : held];
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Keychain };
