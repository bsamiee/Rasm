import { Report } from '@rasm/agent-report';
import { Target } from '@rasm/application-tools/target';
import type { InstalledProduct } from '@rasm/creative-cloud-installation/registry.node';
import { readPreferences } from '@rasm/illustrator/preferences/preferences.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Endpoint, Upstream } from '@rasm/mcp/upstream';
import { Unmatched } from '@rasm/search/unmatched';
import { UXP_HOSTS } from '@rasm/uxp/manifest';
import { Array, Duration, Effect, Equivalence, Function, Option, Record, Result, Stream, SubscriptionRef } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Applications } from '#/applications';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE = Record.fromEntries([
    [
        UXP_HOSTS.AI.product,
        {
            prefix: 'illustrator_',
            server: NetAddress.ipv4Loopback,
            ports: Array.range(18_412, 18_422),
            path: 'v1/mcp',
            headers: (row: InstalledProduct) =>
                readPreferences(row).pipe(
                    Effect.flatMap((held) =>
                        Effect.fromOption(
                            Array.findFirst(held, ({ plugin }) => Option.fromUndefinedOr(plugin.AIMCPServer?.AuthToken)),
                            () => Unmatched.of({ subject: `MCP server token in the preferences of ${row.name}` }),
                        ),
                    ),
                    Effect.map((token): Record.ReadonlyRecord<string, string> => ({ authorization: `Bearer ${token}` })),
                ),
        },
    ],
    [UXP_HOSTS.aftereffects.product, { prefix: 'aftereffects_', server: NetAddress.ipv4Loopback, ports: [3100, 3000], path: 'aftereffects/mcp' }],
    [UXP_HOSTS.premierepro.product, { prefix: 'premiere_', server: NetAddress.ipv4Loopback, ports: [3000], path: 'premiere/mcp' }],
    [UXP_HOSTS.ame.product, { prefix: 'mediaencoder_', server: NetAddress.ipv6Loopback, ports: [3001], path: 'ame/mcp' }],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Native = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${Report.format.list(Record.values(NATIVE).map(({ prefix }) => prefix))}.`,
    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ installed }, server] = yield* Effect.all([Applications, AutomationClient]);
            const proxy = ([row, served]: readonly [InstalledProduct, (typeof NATIVE)[string]]) => {
                const ports = (instances: readonly Instance[]) => Result.transposeMapOption(Array.findFirst(instances, Instance.runs(row)), ({ listeningPorts }) => listeningPorts);
                const port = (open: Option.Option<readonly number[]>) => Option.flatMap(open, (held) => Array.head(Array.intersection(served.ports, held)));
                const early = ToolCall.use(({ returnEarly }) => Target.blocking(row.name, Array.findFirst(Instance.runs(row))).pipe(Effect.provideService(AutomationClient, server), Effect.flatMap(returnEarly)));
                return Upstream.fromHttp({
                    peer: Endpoint.make({ application: row.url, path: served.path }),
                    prefix: served.prefix,
                    refresh: Duration.seconds(30),
                    endpoint: Effect.gen(function* () {
                        const open = yield* Effect.fromResult(ports(yield* SubscriptionRef.get(server.running)));
                        const at = yield* Effect.fromOption(port(open), () => Unmatched.of({ subject: `MCP server port ${row.name} listens on`, candidates: served.ports.map(String) }));
                        const headers = yield* 'headers' in served ? served.headers(row) : Effect.succeed(Record.empty<string, string>());
                        return { url: new URL(served.path, `http://${Host.formatHostPort(Host.hostPortUnsafe(served.server, at))}`), headers };
                    }),
                    presence: SubscriptionRef.changes(server.running).pipe(
                        Stream.map(ports),
                        Stream.changesWith(Result.makeEquivalence(Option.makeEquivalence(Array.makeEquivalence(Equivalence.Number)), Function.constTrue)),
                        Stream.tap((read) => Result.match(read, { onSuccess: () => Effect.void, onFailure: (failure) => Effect.logWarning(`${row.name} listening ports are unread, its MCP server stands as last seen`, failure) })),
                        Stream.filterMap(Function.identity),
                        Stream.map((open) => open.pipe(port, Option.isSome)),
                    ),
                }).pipe(Stream.map(Array.map((each) => new Upstream({ ...each, call: (name, given) => Effect.andThen(early, each.call(name, given)) }))));
            };
            return SubscriptionRef.changes(installed).pipe(
                Stream.map(Array.filterMap((row: InstalledProduct) => Option.match(Record.get(NATIVE, row.product), { onNone: () => Result.failVoid, onSome: (served) => Result.succeed([row, served] as const) }))),
                Stream.changesWith(Array.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ url: Equivalence.mapInput(Equivalence.String, (url: URL) => url.href), version: Equivalence.String }), ([row]: readonly [InstalledProduct, (typeof NATIVE)[string]]) => row))),
                Stream.switchMap((served) => Array.match(Array.map(served, proxy), { onEmpty: () => Stream.succeed([]), onNonEmpty: (upstreams) => Stream.map(Stream.zipLatestAll(...upstreams), Array.flatten) })),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Native };
