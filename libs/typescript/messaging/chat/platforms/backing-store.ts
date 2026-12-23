import { type Duration, Effect, Option, Schema } from 'effect';
import { Persistence } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const BackingStore = {
    open: Effect.fnUntraced(function* <S extends Schema.Top & { readonly Encoded: object; readonly DecodingServices: never; readonly EncodingServices: never }>(storeId: string, schema: S) {
        const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
        const decode = Schema.decodeUnknownEffect(schema);
        const encode = Schema.encodeEffect(schema);
        return {
            get: (key: string) => store.get(key).pipe(Effect.flatMap((raw) => Option.fromUndefinedOr(raw).pipe(Option.map(decode), Effect.transposeOption))),
            set: (key: string, value: S['Type'], ttl?: Duration.Duration) => encode(value).pipe(Effect.flatMap((encoded) => store.set(key, encoded, ttl))),
            remove: store.remove.bind(store),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BackingStore };
