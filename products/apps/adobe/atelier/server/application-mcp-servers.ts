import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Upstream } from '@rasm/mcp/upstream';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Equivalence, Filter, Function, Option, Record, Result, Stream } from 'effect';
import { Host } from 'effect/net';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SERVERS = Record.fromIterableWith(
    Record.values(products).filter((product) => 'server' in product),
    ({ code, host, server }) => [code, { prefix: `${host}_`, ...server }],
);

// --- [TYPES] ---------------------------------------------------------------------------

interface RunningServer {
    readonly application: typeof ApplicationCatalog.Application.Type;
    readonly server: (typeof SERVERS)[string];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ApplicationMcpServers = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${new Intl.ListFormat('en', { style: 'narrow' }).format(Record.values(SERVERS).map(({ prefix }) => prefix))}.`,
    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ changes }, client, { returnEarly }] = yield* Effect.all([ApplicationCatalog, AutomationClient, Target]);
            return changes.pipe(
                Stream.map(Array.filterMap(Filter.fromPredicateOption((application: typeof ApplicationCatalog.Application.Type) => Option.map(Record.get(SERVERS, application.product), (server) => ({ application, server }))))),
                Stream.changesWith(Array.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ url: Equivalence.mapInput(Equivalence.String, (url: URL) => url.href), version: Option.makeEquivalence(Equivalence.String) }), ({ application }: RunningServer) => application))),
                Stream.map(
                    Array.map(({ application, server }: RunningServer) => {
                        const openPorts = (instances: Instances) => Result.transposeMapOption(Array.head(instances.ofApplication(application).sameBundle), ({ listeningPorts }) => listeningPorts);
                        const findHost = (listening: Option.Option<readonly number[]>) => Option.flatMap(listening, (ports) => Array.findFirst(server.hosts, ({ port }) => ports.includes(port)));
                        return Upstream.http({
                            peer: { application: application.url },
                            key: `${server.path} in ${application.url.href}`,
                            label: `${server.path} in ${application.name}`,
                            prefix: server.prefix,
                            endpoint: Effect.gen(function* () {
                                const instances = yield* client.instances.get;
                                const listening = yield* instances.pipe(openPorts, Effect.fromResult);
                                const address = yield* Effect.fromOption(findHost(listening), () => SearchError.from({ _tag: 'Missing' }, `MCP server port ${application.name} listens on`, { candidates: Array.map(server.hosts, ({ port }) => `${port}`) })());
                                const headers = yield* 'headers' in server ? server.headers(application) : Effect.succeed(Record.empty<string, string>());
                                return { url: new URL(server.path, `http://${Host.formatHostPort(address)}`), headers };
                            }),
                            presence: client.instances.changes.pipe(
                                Stream.map(openPorts),
                                Stream.changesWith(Result.makeEquivalence(Option.makeEquivalence(Array.makeEquivalence(Equivalence.Number)), Function.constTrue)),
                                Stream.tap((read) => Result.match(read, { onSuccess: () => Effect.void, onFailure: (failure) => Effect.logWarning(`${application.name} listening ports unread, its MCP server kept as last seen`, failure) })),
                                Stream.filterMap(Function.identity),
                                Stream.map(Function.flow(findHost, Option.isSome)),
                            ),
                            onCall: returnEarly(application),
                        });
                    }),
                ),
                Stream.switchMap((upstreams) => Array.match(upstreams, { onEmpty: () => Stream.succeed([]), onNonEmpty: (streams) => Stream.map(Stream.zipLatestAll(...Array.map(streams, Stream.prepend([Array.empty()]))), Array.flatten) })),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationMcpServers };
