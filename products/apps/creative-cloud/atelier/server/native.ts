import { mcpServer as aftereffects } from '@rasm/aftereffects/preferences/preferences.node';
import { Report } from '@rasm/agent-report';
import { Target } from '@rasm/application-tools/target';
import type { InstalledProduct } from '@rasm/creative-cloud-installation/registry.node';
import { mcpServer as illustrator } from '@rasm/illustrator/preferences/preferences.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Endpoint, Upstream } from '@rasm/mcp/upstream';
import { mcpServer as mediaencoder } from '@rasm/mediaencoder/preferences/preferences.node';
import { mcpServer as premierepro } from '@rasm/premierepro/preferences/preferences.node';
import { Unmatched } from '@rasm/search/unmatched';
import { UXP_HOSTS } from '@rasm/uxp/manifest';
import { Array, Duration, Effect, Equivalence, Function, Option, Record, Result, Stream, SubscriptionRef } from 'effect';
import { Host } from 'effect/net';
import { Applications } from '#/applications';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE = Record.fromEntries([
    [UXP_HOSTS.AI.product, { prefix: 'illustrator_', served: illustrator }],
    [UXP_HOSTS.aftereffects.product, { prefix: 'aftereffects_', served: aftereffects }],
    [UXP_HOSTS.premierepro.product, { prefix: 'premiere_', served: premierepro }],
    [UXP_HOSTS.ame.product, { prefix: 'mediaencoder_', served: mediaencoder }],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const port = (open: Option.Option<readonly number[]>, stated: { readonly ports: readonly number[] }) => Option.flatMap(open, (held) => Array.head(Array.intersection(stated.ports, held)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Native = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${Report.format.list(Record.values(NATIVE).map(({ prefix }) => prefix))}.`,
    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ installed }, server] = yield* Effect.all([Applications, AutomationClient]);
            const proxy = ([row, { prefix, served }]: readonly [InstalledProduct, (typeof NATIVE)[string]]) => {
                const settings = served.read(row);
                const ports = (instances: readonly Instance[]) => Result.transposeMapOption(Array.findFirst(instances, Instance.runs(row)), ({ listeningPorts }) => listeningPorts);
                const early = ToolCall.use(({ returnEarly }) => Target.blocking(row.name, Array.findFirst(Instance.runs(row))).pipe(Effect.provideService(AutomationClient, server), Effect.flatMap(returnEarly)));
                return Upstream.fromHttp({
                    peer: Endpoint.make({ application: row.url, path: served.path }),
                    prefix,
                    refresh: Duration.seconds(30),
                    endpoint: Effect.gen(function* () {
                        const [instances, stated] = yield* Effect.all([SubscriptionRef.get(server.running), settings]);
                        const open = yield* Effect.fromResult(ports(instances));
                        const at = yield* Effect.fromOption(port(open, stated), () => Unmatched.of({ subject: `MCP server port ${row.name} listens on`, candidates: stated.ports.map(String) }));
                        const headers = yield* stated.headers;
                        return { url: new URL(stated.path, `http://${Host.formatHostPort(Host.hostPortUnsafe(stated.server, at))}`), headers };
                    }),
                    presence: SubscriptionRef.changes(server.running).pipe(
                        Stream.map(ports),
                        Stream.changesWith(Result.makeEquivalence(Option.makeEquivalence(Array.makeEquivalence(Equivalence.Number)), Function.constTrue)),
                        Stream.tap((read) => Result.match(read, { onSuccess: () => Effect.void, onFailure: (failure) => Effect.logWarning(`${row.name} listening ports are unread, its MCP server stands as last seen`, failure) })),
                        Stream.filterMap(Function.identity),
                        Stream.mapEffect((open) =>
                            Effect.gen(function* () {
                                const stated = yield* settings;
                                return Option.isSome(port(open, stated));
                            }).pipe(Effect.catch((error) => Effect.as(Effect.logWarning(`${row.name} MCP server preferences are unreadable`, error), false))),
                        ),
                    ),
                }).pipe(Stream.map(Array.map((each) => new Upstream({ ...each, call: (name, given) => Effect.andThen(early, each.call(name, given)) }))));
            };
            return SubscriptionRef.changes(installed).pipe(
                Stream.map(Array.filterMap((row: InstalledProduct) => Option.match(Record.get(NATIVE, row.product), { onNone: () => Result.failVoid, onSome: (entry) => Result.succeed([row, entry] as const) }))),
                Stream.changesWith(Array.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ url: Equivalence.mapInput(Equivalence.String, (url: URL) => url.href), version: Equivalence.String }), ([row]: readonly [InstalledProduct, (typeof NATIVE)[string]]) => row))),
                Stream.switchMap((served) => Array.match(Array.map(served, proxy), { onEmpty: () => Stream.succeed([]), onNonEmpty: (upstreams) => Stream.map(Stream.zipLatestAll(...upstreams), Array.flatten) })),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Native };
