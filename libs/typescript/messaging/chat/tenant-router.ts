import { type Duration, Effect, Layer, LayerMap, Option, Schema } from 'effect';
import { Chat, type ChatAdapter, type ChatThread } from 'effect/chat';
import { ChatDispatchError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class TenantKey extends Schema.Class<TenantKey, { readonly brand: unique symbol }>('TenantKey')({ platform: Schema.NonEmptyString, tenantId: Schema.NonEmptyString }) {
    static readonly fromThread = (thread: ChatThread.ChatThread, tenantOf: (thread: ChatThread.ChatThread) => Option.Option<string>) => Option.flatMap(tenantOf(thread), (tenantId) => Schema.decodeOption(TenantKey)({ platform: thread.platform, tenantId }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const TenantRouter = {
    make: <S, E, R>(resolve: (key: TenantKey) => Effect.Effect<Option.Option<Layer.Layer<S, E, R | ChatAdapter.Registry>>, E, R>, options?: { readonly idleTimeToLive?: Duration.Input | ((key: TenantKey) => Duration.Input) | undefined; readonly preloadKeys?: Iterable<TenantKey> | undefined }) =>
        LayerMap.make(
            (key: TenantKey) =>
                resolve(key).pipe(
                    Effect.flatMap(Effect.fromOption(ChatDispatchError.from({ _tag: 'UnknownTenant', platform: key.platform, tenantId: key.tenantId }, 'tenant-router'))),
                    Effect.map((adapter) => Layer.provideMerge(adapter, Chat.layer)),
                    Layer.unwrap,
                ),
            options,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TenantKey, TenantRouter };
