import { Context, type Duration, Effect, Layer, LayerMap, Option, Schema, String } from 'effect';
import { Chat, type ChatAdapter, type ChatThread } from 'effect/chat';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface TenantRouterOptions<AdapterServices, E, R> {
    readonly resolve: (key: TenantKey) => Effect.Effect<Option.Option<Layer.Layer<AdapterServices, E, R | ChatAdapter.Registry>>, E, R>;
    readonly idleTimeToLive?: Duration.Input | ((key: TenantKey) => Duration.Input) | undefined;
    readonly preloadKeys?: Iterable<TenantKey> | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

class TenantKey extends Schema.Opaque<TenantKey>()(
    Schema.Struct({
        platform: Schema.NonEmptyString,
        tenantId: Schema.NonEmptyString,
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly of = (platform: string, tenantId: string): TenantKey => ({ platform, tenantId });

    static readonly format = (key: TenantKey): string => `${key.platform}:${key.tenantId}`;

    static readonly parse = (encoded: string): Option.Option<TenantKey> => {
        const split = encoded.indexOf(':');
        if (split <= 0 || split === encoded.length - 1) {
            return Option.none();
        }
        return Option.some(TenantKey.of(encoded.slice(0, split), encoded.slice(split + 1)));
    };

    static readonly fromThread = (thread: ChatThread.ChatThread): Option.Option<TenantKey> => {
        const slash = thread.id.indexOf('/');
        if (slash <= 0 || !String.isNonEmpty(thread.platform)) {
            return Option.none();
        }
        return Option.some(TenantKey.of(thread.platform, thread.id.slice(0, slash)));
    };
}

// --- [SERVICES] ------------------------------------------------------------------------

class TenantRouter<AdapterServices = never, E = never> {
    // --- [CONSTRUCTORS]

    static readonly make = Effect.fnUntraced(function* <S, EMake, R>(options: TenantRouterOptions<S, EMake, R>) {
        const { idleTimeToLive, preloadKeys, resolve } = options;
        const map = yield* LayerMap.make(resolveTenantLayer(resolve), {
            idleTimeToLive: toIdleTimeToLive(idleTimeToLive),
            preloadKeys: preloadKeys === undefined ? undefined : Array.from(preloadKeys, TenantKey.format),
        });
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

    layerFor(key: TenantKey): Layer.Layer<Chat.Chat | ChatAdapter.Registry | AdapterServices, E | ChatRuntimeError> {
        return this.#layers.get(TenantKey.format(key));
    }

    withTenant<A, EA, RA>(key: TenantKey, effect: Effect.Effect<A, EA, RA>): Effect.Effect<A, EA | E | ChatRuntimeError, Exclude<RA, Chat.Chat | ChatAdapter.Registry | AdapterServices>> {
        return Effect.provide(effect, this.layerFor(key));
    }

    invalidate(key: TenantKey): Effect.Effect<void> {
        return this.#layers.invalidate(TenantKey.format(key));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unknownTenantError = (platform: string, tenantKey: string) => ChatRuntimeError.of({ _tag: 'UnknownTenant', platform, tenantKey }, 'tenant-router');

const resolveTenantLayer =
    <S, EMake, R>(resolve: TenantRouterOptions<S, EMake, R>['resolve']) =>
    (encoded: string) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const key = yield* Effect.fromOption(TenantKey.parse(encoded), unknownTenantError('unknown', encoded));
                const resolved = yield* resolve(key);
                const adapterLayer = yield* Effect.fromOption(resolved, unknownTenantError(key.platform, key.tenantId));
                return Layer.provideMerge(adapterLayer, Chat.layer);
            }),
        );

const toIdleTimeToLive = (idleTimeToLive: TenantRouterOptions<never, never, never>['idleTimeToLive']): Duration.Input | ((encoded: string) => Duration.Input) | undefined => {
    if (idleTimeToLive === undefined) {
        return undefined;
    }
    if (typeof idleTimeToLive === 'function') {
        return (encoded) => Option.match(TenantKey.parse(encoded), { onNone: () => '0 millis', onSome: idleTimeToLive });
    }
    return idleTimeToLive;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TenantKey, TenantRouter, type TenantRouterOptions };
