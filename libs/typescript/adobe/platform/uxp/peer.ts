import { OriginPolicy } from '@rasm/http/policy/origin';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { Context, Duration, Effect, Exit, Layer, Predicate, Schema, type Scope, Stream } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware, RpcSerialization } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

class UxpPeer extends Schema.Class<UxpPeer, { readonly brand: unique symbol }>('UxpPeer')({ application: Schema.Union([Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'file:')), Schema.String]), plugin: Schema.String }) {
    static readonly path = '/link' as const;
    static readonly origin = 'file://' as const;

    static readonly Event = Schema.Struct({ name: Schema.String, target: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.OptionFromOptionalKey(Schema.Json) });
    static readonly Evaluated = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });
    static readonly Failure = Schema.Union([SearchError, ObjectModelError, Schema.ErrorInstance()]);

    // --- [RPCS]

    static readonly Events = RpcGroup.make(Rpc.make('events', { success: UxpPeer.Event, error: Schema.ErrorInstance(), stream: true }));
    static readonly Evaluate = RpcGroup.make(Rpc.make('evaluate', { payload: Schema.Struct({ code: Schema.String, label: Schema.String }), success: UxpPeer.Evaluated, error: UxpPeer.Failure }));
    static readonly Render = RpcGroup.make(Rpc.make('render', { payload: Schema.Struct({ target: Specifier.FromString }), success: Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int }), error: UxpPeer.Failure }));

    // --- [CONNECTIONS]

    static readonly group = <R extends Rpc.Any>(rpcs: RpcGroup.RpcGroup<R>) => UxpPeer.Events.merge(rpcs.middleware(Exclusive));
    static readonly connect = Effect.fnUntraced(function* <const Protocol extends readonly (readonly [RpcGroup.Any, Layer.Any])[], EA, RA, RD = never, EE extends Error = never, RE = never>({
        endpoint,
        plugin,
        application,
        protocol,
        events = Stream.empty,
        exclusive = Effect.void,
    }: {
        readonly endpoint: URL;
        readonly plugin: string;
        readonly application: Effect.Effect<UxpPeer['application'], EA, RA>;
        readonly protocol: Protocol & { readonly [I in keyof Protocol]: Rpc.ToHandler<RpcGroup.Rpcs<Protocol[I][0]>> extends Layer.Success<Protocol[I][1]> ? Protocol[I] : never };
        readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, EE, RE>;
        readonly exclusive?: Effect.Effect<unknown, ObjectModelError, Scope.Scope | RD>;
    }) {
        const identity = yield* Effect.cachedWithTTL(
            Effect.flatMap(application, (app) => Effect.orDie(encodePeer(UxpPeer.make({ application: app, plugin })))),
            (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
        );
        const gate = Effect.context<RD>().pipe(
            Effect.map((services) => Exclusive.of((request) => Effect.updateContext(exclusive, (scope: Context.Context<Scope.Scope>) => Context.merge(services, scope)).pipe(Effect.andThen(request), Effect.scoped))),
            Layer.effect(Exclusive),
        );
        const group = RpcGroup.make().merge(...protocol.map((entry: Protocol[number]): Protocol[number][0] => entry[0]));
        const handlers = protocol.map((entry: Protocol[number]): Protocol[number][1] => entry[1]);
        return yield* Peer.dial(UxpPeer.group(group), { url: new URL(UxpPeer.path, endpoint), peer: identity, concurrency: 1 }).pipe(Layer.provide([gate, UxpPeer.Events.toLayer({ events: () => Rpc.fork(events) }), RpcSerialization.layerJson, ...handlers]), Layer.launch);
    });
    static readonly wrapBody = (body: string, { awaits = false }: { readonly awaits?: boolean } = {}) => `((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`;
    static readonly listener = (origin: string = UxpPeer.origin) => ({ path: UxpPeer.path, origin: OriginPolicy.make({ trustedOrigins: [origin] }), peer: UxpPeer, key: ({ application, plugin }: UxpPeer) => `${plugin} in ${Predicate.isString(application) ? application : application.href}` });
    static readonly runsIn =
        ({ url, name }: { readonly url: { readonly href: string }; readonly name: string }) =>
        ({ application }: { readonly application: { readonly href: string } | string }) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
}

const Exclusive = RpcMiddleware.Service<{ readonly _tag: '@rasm/uxp/peer/Exclusive' }>()('@rasm/uxp/peer/Exclusive', { error: ObjectModelError });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePeer = Schema.encodeEffect(UxpPeer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPeer };
