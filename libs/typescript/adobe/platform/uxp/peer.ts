import { OriginPolicy } from '@rasm/http/policy/origin';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { PeerRegistry } from '@rasm/rpc/transport/peer-registry';
import { SearchError } from '@rasm/search/errors';
import { Effect, Layer, Predicate, Result, Schema } from 'effect';
import { Rpc, type RpcClient, type RpcClientError, RpcGroup, RpcMiddleware, RpcSerialization } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

const Event = Schema.Struct({ name: Schema.String, target: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.OptionFromOptionalKey(Schema.Json) });
const EvaluateResult = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });
const RenderResult = Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int });
const Failure = Schema.Union([SearchError, ObjectModelError, Schema.ErrorInstance()]);
const Exclusive = RpcMiddleware.Service<{ readonly _tag: '@rasm/uxp/peer/Exclusive' }>()('@rasm/uxp/peer/Exclusive', { error: Failure });

const Events = RpcGroup.make(Rpc.make('events', { success: Event, error: Schema.ErrorInstance(), stream: true }));
const Evaluate = RpcGroup.make(Rpc.make('evaluate', { payload: Schema.Struct({ code: Schema.String, label: Schema.String }), success: EvaluateResult, error: Failure }));
const Render = RpcGroup.make(Rpc.make('render', { payload: Schema.Struct({ target: Specifier.FromString }), success: RenderResult, error: Failure }));

class UxpPeer extends Schema.Class<UxpPeer, { readonly brand: unique symbol }>('UxpPeer')({ application: Schema.Union([Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'file:')), Schema.String]), plugin: Schema.String }) {
    static readonly Event = Event;
    static readonly EvaluateResult = EvaluateResult;
    static readonly RenderResult = RenderResult;
    static readonly Failure = Failure;
    static readonly Exclusive = Exclusive;

    static readonly Events = Events;
    static readonly Evaluate = Evaluate;
    static readonly Render = Render;

    static readonly path = '/link' as const;

    static readonly serialization = Layer.effect(
        RpcSerialization.RpcSerialization,
        Effect.map(RpcSerialization.RpcSerialization, (binary) => ({
            ...binary,
            codecFor: (schema) =>
                Result.getOrElse(
                    Result.try(() => binary.codecFor(schema)),
                    () => binary.codecFor(Schema.fromJsonString(Schema.toCodecJson(schema))),
                ),
        })),
    ).pipe(Layer.provide(RpcSerialization.layerSchemaBinary({ maxFrameSize: 'unbounded' })));

    get key(): string {
        return `${this.plugin} in ${Predicate.isString(this.application) ? this.application : this.application.href}`;
    }

    static readonly listen = <const Groups extends readonly RpcGroup.Any[], EA = never, RA = never, EC = never, RC = never, Client = RpcClient.FromGroup<ReturnType<typeof mergeProtocols<Groups>>, RpcClientError.RpcClientError>>({
        protocols,
        origin = 'file://',
        ...options
    }: Omit<Parameters<typeof PeerRegistry.make<RpcGroup.Rpcs<ReturnType<typeof mergeProtocols<Groups>>>, UxpPeer, never, EA, RA, EC, RC, Client>>[1], 'path' | 'identity' | 'origin'> & { readonly protocols: Groups; readonly origin?: string | undefined }) =>
        PeerRegistry.make(mergeProtocols(protocols), { ...options, path: UxpPeer.path, origin: OriginPolicy.make({ trustedOrigins: [origin] }), identity: { schema: UxpPeer, key: ({ key }) => key } }).pipe(Effect.provide(UxpPeer.serialization));

    static readonly runsIn =
        ({ url, name }: { readonly url: { readonly href: string }; readonly name: string }) =>
        ({ application }: { readonly application: { readonly href: string } | string }) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mergeProtocols = <const Groups extends readonly RpcGroup.Any[]>(protocols: Groups) => Events.merge(Evaluate.merge(Render, ...protocols).middleware(Exclusive));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPeer };
