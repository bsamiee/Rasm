import { OriginPolicy } from '@rasm/http/policy/origin';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Duration, Effect, Exit, Layer, Option, Predicate, Schema, type Scope, Stream, String } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware, RpcSerialization } from 'effect/rpc';
import type { UxpManifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Result = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });
const Failure = Schema.Union([SearchError, ObjectModelError, Schema.ErrorInstance()]);
const EvaluateGroup = RpcGroup.make(Rpc.make('evaluate', { payload: Schema.Struct({ code: Schema.String, label: Schema.String }), success: Result, error: Failure }));
const RenderGroup = RpcGroup.make(Rpc.make('render', { payload: Schema.Struct({ target: Specifier.FromString }), success: Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int }), error: Failure }));

class UxpPeer extends Schema.Class<UxpPeer, { readonly brand: unique symbol }>('UxpPeer')({ application: Schema.Union([Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'file:')), Schema.String]), plugin: Schema.String }) {
    // --- [CONSTANTS]

    static readonly path = '/link' as const;
    static readonly origin = 'file://' as const;

    // --- [SCHEMAS]

    static readonly Event = Schema.Struct({ name: Schema.String, target: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.OptionFromOptionalKey(Schema.Json) });
    static readonly Failure = Failure;

    // --- [RPCS]

    static readonly Events = RpcGroup.make(Rpc.make('events', { success: UxpPeer.Event, error: Schema.ErrorInstance(), stream: true }));
    static readonly Evaluate = Object.assign(EvaluateGroup, {
        Result,
        bind: <E extends typeof Failure.Type, R = never>(evaluate: (code: string, label: string) => Effect.Effect<typeof Result.Type.result, E, R>) => [EvaluateGroup, EvaluateGroup.toLayer({ evaluate: ({ code, label }) => Effect.map(evaluate(code, label), (result) => ({ result })) })] as const,
        wrapBody: (body: string, awaits: boolean) => `((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`,
        formatLabel: (body: string) => `Run ${Array.findFirst(String.linesIterator(body), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`,
    });
    static readonly Render = Object.assign(RenderGroup, { bind: <E extends typeof Failure.Type, R = never>(render: (target: Specifier) => Effect.Effect<Rpc.Success<RpcGroup.Rpcs<typeof RenderGroup>>, E, R>) => [RenderGroup, RenderGroup.toLayer({ render: ({ target }) => render(target) })] as const });

    // --- [OPERATIONS]

    static readonly group = <R extends Rpc.Any>(rpcs: RpcGroup.RpcGroup<R>) => UxpPeer.Events.merge(rpcs.middleware(Dialogs));
    static readonly connect = Effect.fnUntraced(function* <const Protocol extends readonly (readonly [RpcGroup.Any, Layer.Any])[], EA, RA, RD = never, EE extends Error = never, RE = never>(
        manifest: typeof UxpManifest.Identity.Type,
        {
            application,
            protocol,
            events = Stream.empty,
            dialogs = Effect.void,
        }: {
            readonly application: Effect.Effect<UxpPeer['application'], EA, RA>;
            readonly protocol: Protocol & { readonly [I in keyof Protocol]: Rpc.ToHandler<RpcGroup.Rpcs<Protocol[I][0]>> extends Layer.Success<Protocol[I][1]> ? Protocol[I] : never };
            readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, EE, RE>;
            readonly dialogs?: Effect.Effect<unknown, ObjectModelError, Scope.Scope | RD>;
        },
    ) {
        const endpoint = yield* Effect.fromOption(
            Array.findFirst(Array.ensure(manifest.requiredPermissions.network?.domains ?? []), (domain) => decodeWebSocketUrl(domain)),
            () => new Cause.NoSuchElementError(`${manifest.id} manifest: requiredPermissions.network.domains lists no WebSocket URL`),
        );
        const identity = yield* Effect.cachedWithTTL(
            Effect.flatMap(application, (app) => Effect.orDie(encodePeer(UxpPeer.make({ application: app, plugin: manifest.id })))),
            (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
        );
        const gate = Effect.context<RD>().pipe(
            Effect.map((services) => Dialogs.of((request) => Effect.updateContext(dialogs, (scope: Context.Context<Scope.Scope>) => Context.merge(services, scope)).pipe(Effect.andThen(request), Effect.scoped))),
            Layer.effect(Dialogs),
        );
        const group = RpcGroup.make().merge(...protocol.map((entry: Protocol[number]): Protocol[number][0] => entry[0]));
        const handlers = protocol.map((entry: Protocol[number]): Protocol[number][1] => entry[1]);
        return yield* Peer.dial(UxpPeer.group(group), { url: new URL(UxpPeer.path, endpoint), peer: identity, concurrency: 1 }).pipe(Layer.provide([gate, UxpPeer.Events.toLayer({ events: () => Rpc.fork(events) }), RpcSerialization.layerJson, ...handlers]), Layer.launch);
    });
    static readonly listener = (origin: string = UxpPeer.origin) => ({ path: UxpPeer.path, origin: OriginPolicy.make({ trustedOrigins: [origin] }), peer: UxpPeer, key: ({ application, plugin }: UxpPeer) => `${plugin} in ${Predicate.isString(application) ? application : application.href}` });
    static readonly runsIn =
        ({ url, name }: { readonly url: { readonly href: string }; readonly name: string }) =>
        ({ application }: { readonly application: { readonly href: string } | string }) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
}

const decodeWebSocketUrl = Schema.decodeOption(Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'ws:' || protocol === 'wss:')));
const encodePeer = Schema.encodeEffect(UxpPeer);

// --- [SERVICES] ------------------------------------------------------------------------

const Dialogs = RpcMiddleware.Service<{ readonly _tag: '@rasm/uxp/peer/Dialogs' }>()('@rasm/uxp/peer/Dialogs', { error: ObjectModelError });

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPeer };
