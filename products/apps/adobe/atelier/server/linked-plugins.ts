import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Context, Effect, FileSystem, Option, Order, Path, Stream, Struct } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = Pick<ApplicationInterface, 'application' | 'watched'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeLinkedPlugins = Effect.fnUntraced(function* <Plugin extends Pick<Peer<Rpc.Any, UxpPeer>, 'identity' | 'serves'>>(links: { readonly current: Effect.Effect<readonly Plugin[]>; readonly changes: Stream.Stream<readonly Plugin[]> }, identifier: string) {
    const [server, platform] = yield* Effect.all([AutomationClient, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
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
    const awaitLinked = Effect.fnUntraced(function* <Sub extends Rpc.Any>({ application, watched }: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { returnEarly } = yield* ToolCall;
        const unlinked = ObjectModelError.unavailable(`linked plugin of ${application.name}`);
        yield* returnEarly(Stream.succeed({ application: application.name, route: 'Unlinked' }));
        return yield* links.changes.pipe(Stream.flattenIterable, Stream.filter(servesIn(application, group)), Stream.runHead, Effect.flatMap(Effect.fromOption(unlinked)), Effect.raceFirst(Effect.andThen(server.awaitExit(watched.instance), unlinked())));
    });
    const require = Effect.fnUntraced(function* <Sub extends Rpc.Any>(target: Target, group: RpcGroup.RpcGroup<Sub>) {
        const { application } = target;
        const plugins = yield* links.current;
        const refused = SearchError.from({ _tag: 'Missing' }, `linked plugin of ${application.name} serving ${[...group.requests.keys()].join(', ')}`);
        const waitOrRefuse = Effect.gen(function* () {
            const isAwaited = !plugins.some(({ identity }) => UxpPeer.runsIn(application)(identity)) && (yield* isInstalled(application));
            return yield* isAwaited ? awaitLinked(target, group) : refused();
        });
        return yield* Option.match(Array.findFirst(plugins, servesIn(application, group)), { onNone: () => waitOrRefuse, onSome: Effect.succeed });
    });
    return { find: <Sub extends Rpc.Any>(application: Target['application'], group: RpcGroup.RpcGroup<Sub>) => Effect.map(links.current, Array.findFirst(servesIn(application, group))), isInstalled, awaitLinked, require };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeLinkedPlugins };
