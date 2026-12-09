import { Target } from '@rasm/automation-tools/target';
import { readPreferences } from '@rasm/illustrator/preferences.node';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { Upstream } from '@rasm/mcp/client/upstream';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Duration, Effect, Equivalence, Function, Option, Record, Result, Stream, SubscriptionRef, Tuple } from 'effect';
import { Host, NetAddress } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE = Record.fromEntries([
    [
        UxpManifest.hosts.AI.product,
        {
            prefix: 'illustrator_',
            server: NetAddress.ipv4Loopback,
            ports: Array.range(18_412, 18_422),
            path: 'v1/mcp',
            headers: (row: Listed) =>
                readPreferences(row).pipe(
                    Effect.flatMap((held) =>
                        Effect.fromOption(
                            Array.findFirst(held, ({ plugin }) => Option.fromUndefinedOr(plugin.AIMCPServer?.AuthToken)),
                            () => SearchError.of({ subject: `MCP server token in the preferences of ${row.name}` }),
                        ),
                    ),
                    Effect.map((token): Record.ReadonlyRecord<string, string> => ({ authorization: `Bearer ${token}` })),
                ),
        },
    ],
    [UxpManifest.hosts.aftereffects.product, { prefix: 'aftereffects_', server: NetAddress.ipv4Loopback, ports: [3100, 3000], path: 'aftereffects/mcp' }],
    [UxpManifest.hosts.premierepro.product, { prefix: 'premiere_', server: NetAddress.ipv4Loopback, ports: [3000], path: 'premiere/mcp' }],
    [UxpManifest.hosts.ame.product, { prefix: 'mediaencoder_', server: NetAddress.ipv6Loopback, ports: [3001], path: 'ame/mcp' }],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppServers = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${new Intl.ListFormat('en', { style: 'narrow' }).format(Record.values(NATIVE).map(({ prefix }) => prefix))}.`,
    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ changes }, server] = yield* Effect.all([ApplicationCatalog, AutomationClient]);
            return changes.pipe(
                Stream.map(Array.filterMap((row: Listed) => Option.match(Record.get(NATIVE, row.product), { onNone: () => Result.failVoid, onSome: (served) => Result.succeed(Tuple.make(row, served)) }))),
                Stream.changesWith(Array.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ url: Equivalence.mapInput(Equivalence.String, (url: URL) => url.href), version: Option.makeEquivalence(Equivalence.String) }), ([row]: readonly [Listed, (typeof NATIVE)[string]]) => row))),
                Stream.map(
                    Array.map(([row, served]: readonly [Listed, (typeof NATIVE)[string]]) => {
                        const ports = (instances: readonly Instance[]) => Result.transposeMapOption(Array.findFirst(instances, Instance.runs(row)), ({ listeningPorts }) => listeningPorts);
                        const port = (open: Option.Option<readonly number[]>) => Option.flatMap(open, (held) => Array.head(Array.intersection(served.ports, held)));
                        return Upstream.fromHttp({
                            peer: { application: row.url },
                            key: `${served.path} in ${row.url.href}`,
                            label: `${served.path} in ${row.name}`,
                            prefix: served.prefix,
                            refresh: Duration.seconds(30),
                            endpoint: Effect.gen(function* () {
                                const open = yield* Effect.fromResult(ports(yield* SubscriptionRef.get(server.running)));
                                const at = yield* Effect.fromOption(port(open), () => SearchError.of({ subject: `MCP server port ${row.name} listens on`, candidates: served.ports.map(String) }));
                                const headers = yield* 'headers' in served ? served.headers(row) : Effect.succeed(Record.empty<string, string>());
                                return { url: new URL(served.path, `http://${Host.formatHostPort(Host.hostPortUnsafe(served.server, at))}`), headers };
                            }),
                            presence: SubscriptionRef.changes(server.running).pipe(
                                Stream.map(ports),
                                Stream.changesWith(Result.makeEquivalence(Option.makeEquivalence(Array.makeEquivalence(Equivalence.Number)), Function.constTrue)),
                                Stream.tap((read) => Result.match(read, { onSuccess: () => Effect.void, onFailure: (failure) => Effect.logWarning(`${row.name} listening ports unread, its MCP server kept as last seen`, failure) })),
                                Stream.filterMap(Function.identity),
                                Stream.map((open) => open.pipe(port, Option.isSome)),
                            ),
                            onCall: ToolCall.use(({ returnEarly }) => Target.blocking(row.name, Array.findFirst(Instance.runs(row))).pipe(Effect.provideService(AutomationClient, server), Effect.flatMap(returnEarly))),
                        });
                    }),
                ),
                Stream.switchMap((upstreams) => Array.match(upstreams, { onEmpty: () => Stream.succeed([]), onNonEmpty: (held) => Stream.map(Stream.zipLatestAll(...Array.map(held, Stream.prepend([Array.empty()]))), Array.flatten) })),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppServers };
