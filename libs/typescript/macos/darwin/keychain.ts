import { Array, Context, Effect, flow, Layer, Match, Option, Predicate, Record, Result, Schema } from 'effect';
import { CoreFoundation, type PropertyList, type Value } from '#/core-foundation';
import { type Call, DarwinFfi } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Attributes = { readonly [Key in keyof typeof sdk.symbols.SecItem]?: keyof (typeof sdk.symbols.SecItem)[Key] | PropertyList };

// --- [SERVICES] ------------------------------------------------------------------------

class Keychain extends Context.Service<Keychain>()('@rasm/darwin/keychain', {
    make: Effect.gen(function* () {
        const [{ native }, cf] = yield* Effect.all([DarwinFfi, CoreFoundation]);
        const { errSecSuccess, errSecItemNotFound } = sdk.constants;
        const call = (method: string, syscall: string): Call => ({ module: Keychain.key, method, syscall });
        const keys = yield* Effect.all(
            Record.map(sdk.symbols.SecItem, (constants, key) =>
                Effect.forEach(Array.prepend(Object.keys(constants), key), flow(cf.readSymbol, Schema.decodeUnknownEffect(Schema.String))).pipe(Effect.map(([value, ...held]) => ({ value, encoded: new Map(Array.zip(Object.keys(constants), held)), decoded: new Map(Array.zip(held, Object.keys(constants))) }))),
            ),
        ).pipe(Effect.orDie);
        const named = new Map(Record.collect(keys, (key, { value, decoded }) => [value, { key, decoded }] as const));
        const encode = (attributes: Attributes, stack: DisposableStack) =>
            cf.createValue(
                Object.fromEntries(
                    Array.filterMap(Record.toEntries(keys), ([key, { value, encoded }]) => {
                        const held = attributes[key];
                        return held === undefined ? Result.failVoid : Result.succeed([value, Predicate.isString(held) ? (encoded.get(held) ?? held) : held] as const);
                    }),
                ),
                stack,
            );
        const item = (value: Value): Value =>
            Match.value(value).pipe(
                Match.when(Array.isArray<Value>, Array.map(item)),
                Match.when(
                    (held: Value): held is Record.ReadonlyRecord<string, Value> => Predicate.isObject(held) && Object.getPrototypeOf(held) === Object.prototype,
                    (dictionary) =>
                        Object.fromEntries(
                            Record.collect(dictionary, (raw, held) => {
                                const key = named.get(raw);
                                return key === undefined ? [raw, held] : [key.key, Predicate.isString(held) ? (key.decoded.get(held) ?? held) : held];
                            }),
                        ),
                ),
                Match.orElse((held) => held),
            );
        const returned = (result: bigint, stack: DisposableStack) =>
            Option.liftPredicate(result, (held) => held !== 0n).pipe(
                Option.flatMapNullishOr((held) => cf.readValue(stack.adopt(held, native.CFRelease))),
                Option.map(item),
            );
        return {
            copyMatching: (query: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const result = new BigUint64Array(1);
                    const status = native.SecItemCopyMatching(encode(query, stack), result);
                    const [found = 0n] = result;
                    return Match.value(status).pipe(
                        Match.when(errSecSuccess, () => Effect.succeed(returned(found, stack))),
                        Match.when(errSecItemNotFound, () => Effect.succeedNone),
                        Match.orElse((code) => cf.securityRefused(call('copyMatching', 'SecItemCopyMatching'), code)),
                    );
                }),
            add: (attributes: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const result = new BigUint64Array(1);
                    const status = native.SecItemAdd(encode(attributes, stack), result);
                    const [added = 0n] = result;
                    return status === errSecSuccess ? Effect.succeed(returned(added, stack)) : cf.securityRefused(call('add', 'SecItemAdd'), status);
                }),
            update: (query: Attributes, attributes: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const status = native.SecItemUpdate(encode(query, stack), encode(attributes, stack));
                    return status === errSecSuccess ? Effect.void : cf.securityRefused(call('update', 'SecItemUpdate'), status);
                }),
            delete: (query: Attributes) =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    const status = native.SecItemDelete(encode(query, stack));
                    return status === errSecSuccess ? Effect.void : cf.securityRefused(call('delete', 'SecItemDelete'), status);
                }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Layer.merge(CoreFoundation.layer, DarwinFfi.layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Keychain };
