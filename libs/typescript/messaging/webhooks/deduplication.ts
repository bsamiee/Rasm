import { type Cause, Duration, Effect, Option, Predicate, type Scope, TxHashSet } from 'effect';
import { Persistence } from 'effect/persistence';
import { Delivery } from '#/delivery';

// --- [SERVICES] ------------------------------------------------------------------------

class Deduplication {
    // --- [CONSTRUCTORS]

    static readonly make = ({ storeId, ttl }: { readonly storeId: string; readonly ttl?: Duration.Input | undefined }): Effect.Effect<Deduplication, Cause.IllegalArgumentError, Persistence.BackingPersistence | Scope.Scope> =>
        Effect.gen(function* () {
            const expires = Option.liftPredicate(yield* Delivery.validateNonNegativeDuration('deduplicate.ttl', ttl, Duration.hours(24)), Duration.isFinite);
            return new Deduplication(yield* (yield* Persistence.BackingPersistence).make(storeId), yield* TxHashSet.empty<string>(), Option.getOrUndefined(expires));
        });

    readonly #store: Persistence.BackingPersistenceStore;
    readonly #inFlight: TxHashSet.TxHashSet<string>;
    readonly #expires: Duration.Duration | undefined;

    private constructor(store: Persistence.BackingPersistenceStore, inFlight: TxHashSet.TxHashSet<string>, expires: Duration.Duration | undefined) {
        this.#store = store;
        this.#inFlight = inFlight;
        this.#expires = expires;
    }

    // --- [OPERATIONS]

    runOnce<A, E, R>(id: string, work: Effect.Effect<A, E, R>): Effect.Effect<Option.Option<A>, E | Persistence.PersistenceError, R> {
        return Effect.acquireRelease(
            this.#inFlight.pipe(
                TxHashSet.has(id),
                Effect.flatMap((active) => this.#inFlight.pipe(TxHashSet.add(id), Effect.when(Effect.succeed(!active)))),
                Effect.map(Option.isSome),
                Effect.tx,
            ),
            (claimed) => this.#inFlight.pipe(TxHashSet.remove(id), Effect.when(Effect.succeed(claimed))),
        ).pipe(
            Effect.flatMap((claimed) =>
                work.pipe(
                    Effect.tap(() => this.#store.set(id, { seen: true }, this.#expires)),
                    Effect.when(this.#store.get(id).pipe(Effect.map(Predicate.isUndefined))),
                    Effect.when(Effect.succeed(claimed)),
                ),
            ),
            Effect.map(Option.flatten),
            Effect.scoped,
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Deduplication };
