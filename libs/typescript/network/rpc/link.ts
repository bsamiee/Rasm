import { Duration, Effect, Layer, Predicate, Schema, Stream } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { dial, listen } from '#/transport';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATH = '/link';

// --- [MODELS] --------------------------------------------------------------------------

class Link extends Schema.Class<Link, { readonly brand: unique symbol }>('Link')({
    application: Schema.Union([Schema.URLFromString, Schema.String]),
    plugin: Schema.String,
    requests: Schema.String.pipe(Schema.ReadonlySet, Schema.toCodecJson, Schema.fromJsonString, Schema.withConstructorDefault(Effect.succeed(new Set<string>()))),
}) {
    static readonly Event = Schema.Struct({
        name: Schema.String,
        target: Schema.OptionFromOptionalKey(Schema.String),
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
