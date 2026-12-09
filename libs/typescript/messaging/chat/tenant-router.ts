import { type Duration, Effect, Layer, LayerMap, Option, Schema } from 'effect';
import { Chat, type ChatAdapter, type ChatThread } from 'effect/chat';
import { ChatDispatchError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class Key extends Schema.Class<Key, { readonly brand: unique symbol }>('TenantKey')({ platform: Schema.NonEmptyString, tenantId: Schema.NonEmptyString }) {
    static readonly fromThread = (thread: ChatThread.ChatThread, tenantOf: (thread: ChatThread.ChatThread) => Option.Option<string>) => Option.flatMap(tenantOf(thread), (tenantId) => Schema.decodeOption(Key)({ platform: thread.platform, tenantId }));
}

// --- [SERVICES] ------------------------------------------------------------------------

const TenantRouter = {
    Key,
    make: <S, E, R>(resolve: (key: Key) => Effect.Effect<Option.Option<Layer.Layer<S, E, R | ChatAdapter.Registry>>, E, R>, options?: { readonly idleTimeToLive?: Duration.Input | ((key: Key) => Duration.Input) | undefined; readonly preloadKeys?: Iterable<Key> | undefined }) =>
        LayerMap.make(
            (key: Key) =>
                resolve(key).pipe(
                    Effect.flatMap(Effect.fromOption(ChatDispatchError.from({ _tag: 'UnknownTenant', platform: key.platform, tenantId: key.tenantId }, 'tenant-router'))),
                    Effect.map((adapter) => Layer.provideMerge(adapter, Chat.layer)),
                    Layer.unwrap,
                ),
            options,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TenantRouter };
