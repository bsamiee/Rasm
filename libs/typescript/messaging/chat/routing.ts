import { Context, type Duration, Effect, Layer, LayerMap, Option, Predicate, Schema, String } from 'effect';
import { Chat, type ChatAdapter, type ChatThread } from 'effect/chat';
import { ChatRuntimeError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Key = typeof TenantRouter.Key.Type;

// --- [SERVICES] ------------------------------------------------------------------------

class TenantRouter<AdapterServices = never, E = never> {
    // --- [CONSTRUCTORS]

    static readonly Key = class Key extends Schema.Class<Key, { readonly brand: unique symbol }>('TenantKey')({ platform: Schema.NonEmptyString, tenantId: Schema.NonEmptyString }) {
        static readonly fromThread = (thread: ChatThread.ChatThread): Option.Option<Key> => Option.liftPredicate(String.split(thread.id, '/'), Predicate.isTupleOfAtLeast(2)).pipe(Option.flatMap(([tenantId]) => Schema.decodeOption(Key)({ platform: thread.platform, tenantId })));
    };

    static readonly make = Effect.fnUntraced(function* <S, EMake, R>(options: {
        readonly resolve: (key: Key) => Effect.Effect<Option.Option<Layer.Layer<S, EMake, R | ChatAdapter.Registry>>, EMake, R>;
        readonly idleTimeToLive?: Duration.Input | ((key: Key) => Duration.Input) | undefined;
        readonly preloadKeys?: Iterable<Key> | undefined;
    }) {
        return new TenantRouter<S, EMake>(
            yield* LayerMap.make(
                (key: Key) =>
                    options.resolve(key).pipe(
                        Effect.flatMap(Effect.fromOption(ChatRuntimeError.of({ _tag: 'UnknownTenant', platform: key.platform, tenantKey: key.tenantId }, 'tenant-router'))),
                        Effect.map((adapter) => Layer.provideMerge(adapter, Chat.layer)),
                        Layer.unwrap,
                    ),
                { idleTimeToLive: options.idleTimeToLive, preloadKeys: options.preloadKeys },
            ),
        );
    });

    static readonly service =
        <Self>() =>
        <const Id extends string, S = never, ES = never>(id: Id) =>
            Context.Service<Self, TenantRouter<S, ES>>()(id);

    readonly #layers: LayerMap.LayerMap<Key, Chat.Chat | ChatAdapter.Registry | AdapterServices, E | ChatRuntimeError>;

    private constructor(layers: LayerMap.LayerMap<Key, Chat.Chat | ChatAdapter.Registry | AdapterServices, E | ChatRuntimeError>) {
        this.#layers = layers;
    }

    // --- [OPERATIONS]

    layerFor(key: Key) {
        return this.#layers.get(key);
    }

    withTenant<A, EA, RA>(key: Key, effect: Effect.Effect<A, EA, RA>): Effect.Effect<A, EA | E | ChatRuntimeError, Exclude<RA, Chat.Chat | ChatAdapter.Registry | AdapterServices>> {
        return this.#layers.contextEffect(key).pipe(
            Effect.flatMap((context) => Effect.provideContext(effect, context)),
            Effect.scoped,
        );
    }

    invalidate(key: Key) {
        return this.#layers.invalidate(key);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TenantRouter };
