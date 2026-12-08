import { type Duration, Effect, Option, Schema } from 'effect';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

const BackingStore = {
    open: Effect.fnUntraced(function* <S extends Schema.Top & { readonly Encoded: object; readonly DecodingServices: never; readonly EncodingServices: never }>(storeId: string, schema: S) {
        const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
        const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
        return {
            get: (key: string) =>
                store.get(key).pipe(
                    Effect.flatMap((raw) => Option.fromUndefinedOr(raw).pipe(Option.map(Schema.decodeUnknownEffect(schema)), Effect.transposeOption)),
                    Effect.mapError(mapError),
                ),
            set: (key: string, value: S['Type'], ttl?: Duration.Duration) =>
                Schema.encodeEffect(schema)(value).pipe(
                    Effect.flatMap((encoded) => store.set(key, encoded, ttl)),
                    Effect.mapError(mapError),
                ),
            remove: (key: string) => store.remove(key).pipe(Effect.mapError(mapError)),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BackingStore };
