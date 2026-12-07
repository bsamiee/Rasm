import { type Duration, Effect, Option, Schema, TxHashSet } from 'effect';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

// --- [SERVICES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* <S extends Schema.Top & { readonly DecodingServices: never }>(storeId: string, schema: S) {
    const persistence = yield* Persistence.BackingPersistence;
    const store = yield* persistence.make(storeId);
    const inFlight = yield* TxHashSet.empty<string>();
    const mapError = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
    const decode = Schema.decodeUnknownOption(schema);

    const get = (key: string): Effect.Effect<Option.Option<S['Type']>, ChatRuntimeError> =>
        store.get(key).pipe(
            Effect.mapBoth({
                onSuccess: (raw) => Option.fromUndefinedOr(raw).pipe(Option.flatMap(decode)),
                onFailure: mapError,
            }),
        );

    const set = (key: string, value: object, ttl?: Duration.Duration): Effect.Effect<void, ChatRuntimeError> => store.set(key, value, ttl).pipe(Effect.mapError(mapError));

    const remove = (key: string): Effect.Effect<void, ChatRuntimeError> => store.remove(key).pipe(Effect.mapError(mapError));

    const tryClaim = (key: string): Effect.Effect<boolean> =>
        TxHashSet.has(inFlight, key).pipe(
            Effect.flatMap((active) => (active ? Effect.succeed(false) : TxHashSet.add(inFlight, key).pipe(Effect.as(true)))),
            Effect.tx,
        );

    const executeAndMark = Effect.fnUntraced(function* <A, E, R>(key: string, marker: object, ttl: Duration.Duration | undefined, work: Effect.Effect<A, E, R>) {
        const result = yield* work;
        yield* set(key, marker, ttl);
        return Option.some(result);
    });

    const runIfUnseen = <A, E, R>(key: string, marker: object, ttl: Duration.Duration | undefined, work: Effect.Effect<A, E, R>) =>
        Effect.flatMap(
            get(key),
            Option.match({
                onSome: () => Effect.succeedNone,
                onNone: () => executeAndMark(key, marker, ttl, work),
            }),
        );

    const runOnce = <A, E, R>(key: string, marker: object, ttl: Duration.Duration | undefined, work: Effect.Effect<A, E, R>): Effect.Effect<Option.Option<A>, E | ChatRuntimeError, R> =>
        Effect.acquireRelease(tryClaim(key), (claimed) => (claimed ? TxHashSet.remove(inFlight, key).pipe(Effect.asVoid) : Effect.void)).pipe(
            Effect.flatMap((claimed) => (claimed ? runIfUnseen(key, marker, ttl, work) : Effect.succeedNone)),
            Effect.scoped,
        );

    return { get, set, remove, runOnce } as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const BackingStore = {
    open,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { BackingStore };
