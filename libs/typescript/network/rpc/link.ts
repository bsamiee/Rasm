import { Duration, Effect, Layer, Predicate, Schema, Stream } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { dial, listen } from '#/transport';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATH = '/link';

// --- [MODELS] --------------------------------------------------------------------------

class Link extends Schema.Class<Link, { readonly brand: unique symbol }>('Link')({
    application: Schema.Union([Schema.URLFromString.annotate({ description: 'Host application bundle URL with trailing slash' }), Schema.String.annotate({ description: 'Host application name, from a host that reports no bundle path' })]),
    plugin: Schema.String.annotate({ description: 'Plugin identifier inside its host application' }),
    requests: Schema.String.pipe(Schema.ReadonlySet, Schema.toCodecJson, Schema.fromJsonString)
        .annotate({ description: 'Requests the plugin serves' })
        .pipe(Schema.withConstructorDefault(Effect.succeed(new Set<string>()))),
}) {
    static readonly Event = Schema.Struct({
        name: Schema.String.annotate({ description: 'Host event name as the host API states it' }),
        target: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Specifier of the object the event concerns' })),
        detail: Schema.OptionFromOptionalKey(Schema.Json),
    });
    static readonly Rpcs = RpcGroup.make(Rpc.make('events', { success: Link.Event, error: Schema.ErrorInstance(), stream: true }));
    static readonly key = ({ application, plugin }: Link) => `${plugin} in ${String(application)}`;
    static readonly serves =
        <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>) =>
        ({ requests }: Link) =>
            requests.isSupersetOf(group.requests);
    static readonly runsIn =
        ({ url, name }: { readonly url: URL; readonly name: string }) =>
        ({ application }: Pick<Link, 'application'>) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
    static readonly dial = <Rpcs extends Rpc.Any, H, EH, RH, E, R, EE extends Error = never, RE = never>(
        group: RpcGroup.RpcGroup<Rpcs>,
        handlers: Layer.Layer<H, EH, RH>,
        { url, peer, events = Stream.empty }: { readonly url: URL; readonly peer: Effect.Effect<Pick<Link, 'application' | 'plugin'>, E, R>; readonly events?: Stream.Stream<typeof Link.Event.Type, EE, RE> },
    ) =>
        dial(Link.Rpcs.merge(group), Layer.merge(handlers, Link.Rpcs.toLayer({ events: () => Rpc.fork(events) })), {
            url: new URL(PATH, url),
            redial: Duration.seconds(1),
            peer: Effect.flatMap(peer, (identity) => Effect.orDie(Schema.encodeEffect(Link)(Link.make({ ...identity, requests: new Set(group.requests.keys()) })))),
        });
    static readonly listen = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, origin: string) => listen(Link.Rpcs.merge(group), { path: PATH, origin, peer: Link, key: Link.key });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Link };
