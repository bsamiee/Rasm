import { type Duration, Effect, Option, Schema } from 'effect';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

const BackingStore = {
    open: Effect.fnUntraced(function* <S extends Schema.Top & { readonly DecodingServices: never }>(storeId: string, schema: S) {
        const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
        const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
        return {
            get: (key: string): Effect.Effect<Option.Option<S['Type']>, ChatRuntimeError> =>
                store.get(key).pipe(
                    Effect.mapBoth({
                        onSuccess: (raw) => Option.fromUndefinedOr(raw).pipe(Option.flatMap(Schema.decodeUnknownOption(schema))),
                        onFailure: mapError,
                    }),
                ),
            set: (key: string, value: object, ttl?: Duration.Duration): Effect.Effect<void, ChatRuntimeError> => store.set(key, value, ttl).pipe(Effect.mapError(mapError)),
            remove: (key: string): Effect.Effect<void, ChatRuntimeError> => store.remove(key).pipe(Effect.mapError(mapError)),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BackingStore };
