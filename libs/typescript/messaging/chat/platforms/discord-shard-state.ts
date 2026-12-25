import { type ShardState, ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { Cause, Effect, Exit, Layer, Option, Schema } from 'effect';
import { Persistable, Persistence } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

class ShardKey extends Persistable.Class<{ payload: { readonly id: number; readonly count: number } }>()('ShardKey', { primaryKey: ({ id, count }) => `${id}/${count}`, success: Schema.Struct({ resumeUrl: Schema.String, sequence: Schema.NullOr(Schema.Finite), sessionId: Schema.String }) }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const withFallback =
    <A>(fallback: A) =>
    (effect: Effect.Effect<A, Persistence.PersistenceError | Schema.SchemaError>) =>
        Effect.catch(effect, (error) => Effect.logWarning('Discord shard state unavailable', Cause.fail(error)).pipe(Effect.as(fallback)));

const DiscordShardState = {
    layer: ({ storeId = 'chat/discord-shards' }: { readonly storeId?: string | undefined } = {}) =>
        Persistence.Persistence.use((persistence) => persistence.make({ storeId })).pipe(
            Effect.map((store) => ({
                forShard: ([id, count]: readonly [id: number, count: number]) => {
                    const key = new ShardKey({ id, count });
                    return {
                        get: store.get(key).pipe(
                            Effect.flatMap((exit) => Effect.transposeOption(Option.fromUndefinedOr(exit))),
                            withFallback(Option.none<ShardState>()),
                        ),
                        set: (state: ShardState) => store.set(key, Exit.succeed(state)).pipe(withFallback<void>(undefined)),
                        clear: store.remove(key).pipe(withFallback<void>(undefined)),
                    };
                },
            })),
            Layer.effect(ShardStateStore),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { DiscordShardState };
