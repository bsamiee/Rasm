import { PeerRegistry } from '@rasm/rpc/transport/peer-registry';
import { Array, Cause, Context, Duration, Effect, Exit, Layer, Option, Schema, type Scope, Stream } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import type { Socket } from 'effect/socket';
import { UxpApplication } from '#/application';
import { UxpPeer } from '#/peer';
import { UxpPlugin } from '#/plugin';

// --- [TYPES] ---------------------------------------------------------------------------

interface Protocol<Handled, Observed> {
    readonly group: RpcGroup.Any;
    readonly handlers: Layer.Layer<never, never, Handled>;
    readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, Error, Observed> | undefined;
}

class UxpLink extends Context.Service<UxpLink, { readonly url: URL; readonly peer: Effect.Effect<UxpPeer, typeof UxpPeer.Failure.Type> }>()('@rasm/uxp/link/UxpLink') {
    static readonly layer = <Handled = never, Observed = never>({ protocols = [], url }: { readonly protocols?: readonly Protocol<Handled, Observed>[]; readonly url?: URL | undefined } = {}): Layer.Layer<
        UxpLink,
        Cause.NoSuchElementError,
        UxpApplication | UxpPlugin | Socket.WebSocketConstructor | Exclude<Handled | Observed, Scope.Scope>
    > =>
        Effect.gen(function* () {
            const [application, manifest, services] = yield* Effect.all([UxpApplication, UxpPlugin, Effect.context<Handled | Observed>()]);
            const endpoint = yield* Effect.fromOption(
                Option.orElse(Option.fromUndefinedOr(url), () => Array.findFirst(Array.ensure(manifest.requiredPermissions.network?.domains ?? []), (domain) => decodeWebSocketUrl(domain))),
                () => new Cause.NoSuchElementError(`${manifest.id}: no WebSocket URL in requiredPermissions.network.domains of its manifest`),
            );
            const peer = yield* Effect.cachedWithTTL(
                Effect.map(application.bundle, (bundle) => UxpPeer.make({ application: bundle, plugin: manifest.id })),
                (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
            );
            const allProtocols: readonly Protocol<never, never>[] = [
                ...Array.map(Option.toArray(application.execute), (execute) => ({ group: UxpPeer.Evaluate, handlers: UxpPeer.Evaluate.toLayer({ evaluate: ({ code, label }) => Effect.map(execute(code, label), (result) => ({ result })) }) })),
                ...Array.map(Option.toArray(application.render), (render) => ({ group: UxpPeer.Render, handlers: UxpPeer.Render.toLayer({ render: ({ target }) => render(target) }) })),
                ...protocols.map(({ group, handlers, events = Stream.empty }) => ({ group, handlers: Layer.provide(handlers, Layer.succeedContext(services)), events: Stream.provideContext(events, services) })),
            ];
            const events = Stream.mergeAll([application.events, ...allProtocols.flatMap((protocol) => Array.fromNullishOr(protocol.events))], { concurrency: 'unbounded' });
            const group = RpcGroup.make()
                .merge(...allProtocols.map((protocol) => protocol.group))
                .middleware(UxpPeer.Exclusive);
            return PeerRegistry.dial(UxpPeer.Events.merge(group), { url: new URL(UxpPeer.path, endpoint), identity: Effect.flatMap(peer, (identity) => Effect.orDie(encodePeer(identity))), server: { concurrency: 1 } }).pipe(
                Effect.ignoreCause({ log: 'Error', message: 'link to the server ended' }),
                Effect.forkScoped,
                Layer.effectDiscard,
                Layer.provide([Layer.succeed(UxpPeer.Exclusive, (request) => Effect.andThen(application.exclusive, request).pipe(Effect.scoped)), UxpPeer.Events.toLayer({ events: () => Rpc.fork(events) }), UxpPeer.serialization, ...allProtocols.map(({ handlers }) => handlers)]),
                Layer.merge(Layer.succeed(UxpLink, { url: endpoint, peer })),
            );
        }).pipe(Layer.unwrap);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeWebSocketUrl = Schema.decodeOption(Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'ws:' || protocol === 'wss:')));
const encodePeer = Schema.encodeEffect(UxpPeer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpLink };
