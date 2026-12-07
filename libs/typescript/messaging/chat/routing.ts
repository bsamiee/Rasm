import { Context, type Duration, Effect, Layer, LayerMap, Option, Predicate, Schema, String } from 'effect';
import { Chat, type ChatAdapter, type ChatThread } from 'effect/chat';
import { ChatRuntimeError } from '#/error';

// --- [MODELS] --------------------------------------------------------------------------

class TenantKey extends Schema.Opaque<TenantKey>()(Schema.Struct({ platform: Schema.NonEmptyString, tenantId: Schema.NonEmptyString })) {
    static readonly of = (platform: string, tenantId: string): TenantKey => ({ platform, tenantId });
    static readonly format = (key: TenantKey) => `${key.platform}:${key.tenantId}`;
    static readonly parse = (encoded: string): Option.Option<TenantKey> => {
        const split = encoded.indexOf(':');
        return split > 0 && split < encoded.length - 1 ? Option.some(TenantKey.of(encoded.slice(0, split), encoded.slice(split + 1))) : Option.none();
    };
    static readonly fromThread = (thread: ChatThread.ChatThread): Option.Option<TenantKey> => {
        const slash = thread.id.indexOf('/');
        return slash > 0 && String.isNonEmpty(thread.platform) ? Option.some(TenantKey.of(thread.platform, thread.id.slice(0, slash))) : Option.none();
    };
}

// --- [SERVICES] ------------------------------------------------------------------------

class TenantRouter<AdapterServices = never, E = never> {
    // --- [CONSTRUCTORS]

    static readonly Key = TenantKey;

    static readonly make = Effect.fnUntraced(function* <S, EMake, R>(options: {
        readonly resolve: (key: TenantKey) => Effect.Effect<Option.Option<Layer.Layer<S, EMake, R | ChatAdapter.Registry>>, EMake, R>;
        readonly idleTimeToLive?: Duration.Input | ((key: TenantKey) => Duration.Input) | undefined;
        readonly preloadKeys?: Iterable<TenantKey> | undefined;
    }) {
        const { idleTimeToLive, preloadKeys, resolve } = options;
        const map = yield* LayerMap.make(
            (encoded: string) =>
                Layer.unwrap(
                    Effect.gen(function* () {
                        const key = yield* Effect.fromOption(TenantKey.parse(encoded), ChatRuntimeError.of({ _tag: 'UnknownTenant', platform: 'unknown', tenantKey: encoded }, 'tenant-router'));
                        const adapter = yield* Effect.fromOption(yield* resolve(key), ChatRuntimeError.of({ _tag: 'UnknownTenant', platform: key.platform, tenantKey: key.tenantId }, 'tenant-router'));
                        return Layer.provideMerge(adapter, Chat.layer);
                    }),
                ),
            {
                idleTimeToLive: Predicate.isFunction(idleTimeToLive) ? (encoded) => Option.match(TenantKey.parse(encoded), { onNone: () => '0 millis', onSome: idleTimeToLive }) : idleTimeToLive,
                preloadKeys: preloadKeys === undefined ? undefined : Array.from(preloadKeys, TenantKey.format),
            },
        );
        return new TenantRouter<S, EMake>(map);
    });

    static readonly service =
        <Self>() =>
        <const Id extends string, S = never, ES = never>(id: Id) =>
            Context.Service<Self, TenantRouter<S, ES>>()(id);

    readonly #layers: LayerMap.LayerMap<string, Chat.Chat | ChatAdapter.Registry | AdapterServices, E | ChatRuntimeError>;

    private constructor(layers: LayerMap.LayerMap<string, Chat.Chat | ChatAdapter.Registry | AdapterServices, E | ChatRuntimeError>) {
        this.#layers = layers;
    }

    // --- [OPERATIONS]

    layerFor(key: TenantKey) {
        return this.#layers.get(TenantKey.format(key));
    }

    withTenant<A, EA, RA>(key: TenantKey, effect: Effect.Effect<A, EA, RA>): Effect.Effect<A, EA | E | ChatRuntimeError, Exclude<RA, Chat.Chat | ChatAdapter.Registry | AdapterServices>> {
        return this.#layers.contextEffect(TenantKey.format(key)).pipe(
            Effect.flatMap((context) => Effect.provideContext(effect, context)),
            Effect.scoped,
        );
    }

    invalidate(key: TenantKey) {
        return this.#layers.invalidate(TenantKey.format(key));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TenantRouter };
