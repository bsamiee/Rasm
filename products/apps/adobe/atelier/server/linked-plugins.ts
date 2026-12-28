import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { ToolCall } from '@rasm/mcp/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Context, Effect, FileSystem, Option, Order, Path, Predicate, Stream, Struct } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = Pick<ApplicationInterface, 'application' | 'watched'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeLinkedPlugins = Effect.fnUntraced(function* <Plugin extends Pick<Peer<Rpc.Any, UxpPeer>, 'identity' | 'serves'>>(links: { readonly current: Effect.Effect<readonly Plugin[]>; readonly changes: Stream.Stream<readonly Plugin[]> }, identifier: string) {
    const [server, platform] = yield* Effect.all([AutomationClient, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
    const snapshot = Effect.all([server.instances.get, links.current]);
    const ownerOf = (identity: UxpPeer, listed: Instances) => {
        const owners = listed.running.filter(({ url, name }) => UxpPeer.runsIn({ url, name: name ?? '' })(identity));
        return Predicate.isTupleOf(owners, 1) ? owners[0] : undefined;
    };
    const owner = (identity: UxpPeer, instance?: Target['watched']['instance']) => Effect.flatMap(snapshot, ([listed, plugins]) => {
        const running = ownerOf(identity, listed);
        return running !== undefined && (instance === undefined || running.instance === instance) && plugins.some((plugin) => plugin.identity === identity)
            ? Effect.succeed(running)
            : Effect.fail(AutomationError.of({ _tag: 'undelivered' }, identity.key));
    });
    const isInstalled = Effect.fnUntraced(function* ({ product, version }: Target['application']) {
        const app = Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].product === product && UxpManifest.hosts[key].pluginsInfo);
        const registry = yield* Effect.updateContext(app.pipe(Option.map(UxpPackage.listInstalled), Effect.transposeOption), (current: Context.Context<never>) => Context.merge(platform, current));
        return Option.exists(registry, (entries) => entries.some(({ pluginId, status, hostMinVersion }) => pluginId.startsWith(`${identifier}.`) && status === 'enabled' && hostMinVersion !== undefined && Option.exists(version, Order.isGreaterThanOrEqualTo(AdobeInstallation.VersionOrder)(hostMinVersion))));
    });
    const select = <Sub extends Rpc.Any>({ application, watched }: Target, group: RpcGroup.RpcGroup<Sub>) => ([listed, plugins]: Effect.Success<typeof snapshot>) => {
        const { sameBundle } = listed.ofApplication(application);
        const unique = Predicate.isTupleOf(sameBundle, 1) && sameBundle[0].instance === watched.instance;
        const matches = unique ? plugins.filter(({ identity }) => UxpPeer.runsIn(application)(identity)) : [];
        return {
            peer: Array.findFirst(matches, (plugin) => plugin.serves(group) && ownerOf(plugin.identity, listed)?.instance === watched.instance),
            waiting: unique && Array.isReadonlyArrayEmpty(matches),
        };
    };
    const lookup = Effect.fnUntraced(function* <Sub extends Rpc.Any>(target: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { peer, waiting } = yield* Effect.map(snapshot, select(target, group));
        return { peer, canAwait: waiting && Option.isSome(target.application.version) ? isInstalled(target.application) : Effect.succeed(false) };
    });
    const awaitLinked = Effect.fnUntraced(function* <Sub extends Rpc.Any>(target: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { application, watched } = target;
        const { returnEarly } = yield* ToolCall;
        const unlinked = ObjectModelError.unavailable(`linked plugin of ${application.name}`);
        return yield* Stream.zipLatestAll(server.instances.changes, links.changes).pipe(
            Stream.map(select(target, group)),
            Stream.changesWith((before, after) => before.waiting === after.waiting),
            Stream.tap(({ waiting }) => waiting ? returnEarly(Stream.succeed({ application: application.name, route: 'Unlinked' })) : Effect.void),
            Stream.dropWhile(Struct.get('waiting')),
            Stream.runHead,
            Effect.flatMap((ready) => Effect.fromOption(Option.flatMap(ready, Struct.get('peer')), unlinked)),
            Effect.tap(({ identity }) => owner(identity, watched.instance)),
            Effect.raceFirst(server.ended),
        );
    });
    const require = Effect.fnUntraced(function* <Sub extends Rpc.Any>(target: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { peer, canAwait } = yield* lookup(target, group);
        return yield* (yield* canAwait)
            ? awaitLinked(target, group)
            : Effect.fromOption(peer, () => SearchError.of({ _tag: 'Missing' }, `linked plugin for ${target.application.name} process ${target.watched.instance} serving ${[...group.requests.keys()].join(', ')}`));
    });
    return { lookup, awaitLinked, require, owner };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeLinkedPlugins };
