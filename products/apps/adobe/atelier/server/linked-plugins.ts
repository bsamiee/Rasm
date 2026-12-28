import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Context, Effect, FileSystem, Option, Order, Path, Result, Stream, Struct } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = Pick<ApplicationInterface, 'application' | 'watched'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeLinkedPlugins = Effect.fnUntraced(function* <Plugin extends Pick<Peer<Rpc.Any, UxpPeer>, 'identity' | 'serves'>>(links: { readonly current: Effect.Effect<readonly Plugin[]>; readonly changes: Stream.Stream<readonly Plugin[]> }, identifier: string) {
    const [server, platform] = yield* Effect.all([AutomationClient, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
    const isUnique = ({ application, watched }: Target, listed: Instances) => {
        const [running, ...others] = listed.ofApplication(application).sameBundle;
        return running?.instance === watched.instance && Array.isReadonlyArrayEmpty(others);
    };
    const servesIn =
        <Sub extends Rpc.Any>(application: Target['application'], group: RpcGroup.RpcGroup<Sub>) =>
        (plugin: Plugin) =>
            UxpPeer.runsIn(application)(plugin.identity) && plugin.serves(group);
    const isInstalled = Effect.fnUntraced(function* ({ product, version }: Target['application']) {
        const app = Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].product === product);
        const registry = yield* Effect.updateContext(app.pipe(Option.map(UxpPackage.listInstalled), Effect.transposeOption), (current: Context.Context<never>) => Context.merge(platform, current));
        return Option.getOrElse(registry, Array.empty)
            .filter(({ pluginId, status }) => pluginId.startsWith(`${identifier}.`) && status === 'enabled')
            .some(({ hostMinVersion }) => hostMinVersion !== undefined && Option.exists(version, Order.isGreaterThanOrEqualTo(AdobeInstallation.VersionOrder)(hostMinVersion)));
    });
    const lookup = Effect.fnUntraced(function* <Sub extends Rpc.Any>(target: Target, group: RpcGroup.RpcGroup<Sub>) {
        const [plugins, listed] = yield* Effect.all([links.current, server.instances.get]);
        const unique = isUnique(target, listed);
        const matches = unique ? plugins.filter(({ identity }) => UxpPeer.runsIn(target.application)(identity)) : [];
        return {
            peer: Array.findFirst(matches, (plugin) => plugin.serves(group)),
            canAwait: unique && Array.isReadonlyArrayEmpty(matches) ? isInstalled(target.application) : Effect.succeed(false),
        };
    });
    const awaitLinked = Effect.fnUntraced(function* <Sub extends Rpc.Any>({ application, watched }: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { returnEarly } = yield* ToolCall;
        const unlinked = ObjectModelError.unavailable(`linked plugin of ${application.name}`);
        yield* returnEarly(Stream.succeed({ application: application.name, route: 'Unlinked' }));
        return yield* Stream.zipLatestAll(links.changes, server.instances.changes).pipe(
            Stream.filterMap(([plugins, listed]) =>
                isUnique({ application, watched }, listed)
                    ? Result.map(Result.fromOption(Array.findFirst(plugins, servesIn(application, group)), () => undefined), Option.some)
                    : Result.succeed(Option.none<Plugin>()),
            ),
            Stream.runHead,
            Effect.map(Option.flatten),
            Effect.flatMap(Effect.fromOption(unlinked)),
            Effect.raceFirst(Effect.andThen(server.awaitExit(watched.instance), unlinked())),
        );
    });
    const require = Effect.fnUntraced(function* <Sub extends Rpc.Any>(target: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { peer, canAwait } = yield* lookup(target, group);
        return yield* Option.match(peer, {
            onNone: Effect.fnUntraced(function* () {
                return yield* (yield* canAwait)
                    ? awaitLinked(target, group)
                    : SearchError.from({ _tag: 'Missing' }, `linked plugin for ${target.application.name} process ${target.watched.instance} serving ${[...group.requests.keys()].join(', ')}`)();
            }),
            onSome: Effect.succeed,
        });
    });
    return { lookup, awaitLinked, require };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeLinkedPlugins };
