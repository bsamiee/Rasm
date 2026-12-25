import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Upstream } from '@rasm/mcp/client/upstream';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { SearchError } from '@rasm/search/errors';
import { Array, Duration, Effect, Equivalence, Filter, Function, Option, Record, Result, Stream, Tuple } from 'effect';
import { Host } from 'effect/net';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SERVED = Record.fromIterableWith(
    Record.values(products).filter((product) => 'server' in product),
    ({ code, host, server }) => [code, { prefix: `${host}_`, ...server }],
);

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const ApplicationMcpServers = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${new Intl.ListFormat('en', { style: 'narrow' }).format(Record.values(SERVED).map(({ prefix }) => prefix))}.`,
    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ changes }, client] = yield* Effect.all([ApplicationCatalog, AutomationClient]);
            return changes.pipe(
                Stream.map(Array.filterMap(Filter.fromPredicateOption((row: Listed) => Option.map(Record.get(SERVED, row.product), (served) => Tuple.make(row, served))))),
                Stream.changesWith(Array.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ url: Equivalence.mapInput(Equivalence.String, (url: URL) => url.href), version: Option.makeEquivalence(Equivalence.String) }), ([row]: readonly [Listed, (typeof SERVED)[string]]) => row))),
                Stream.map(
                    Array.map(([row, served]: readonly [Listed, (typeof SERVED)[string]]) => {
                        const ports = (instances: Instances) => Result.transposeMapOption(Array.head(instances.of(row).here), ({ listeningPorts }) => listeningPorts);
                        const host = (open: Option.Option<readonly number[]>) => Option.flatMap(open, (held) => Array.findFirst(served.hosts, ({ port }) => held.includes(port)));
                        return Upstream.fromHttp({
                            peer: { application: row.url },
                            key: `${served.path} in ${row.url.href}`,
                            label: `${served.path} in ${row.name}`,
                            prefix: served.prefix,
                            refresh: Duration.seconds(30),
                            endpoint: Effect.gen(function* () {
                                const instances = yield* client.instances.get;
                                const open = yield* instances.pipe(ports, Effect.fromResult);
                                const at = yield* Effect.fromOption(host(open), () => SearchError.from({ _tag: 'Missing' }, `MCP server port ${row.name} listens on`, { candidates: Array.map(served.hosts, ({ port }) => `${port}`) })());
                                const headers = yield* 'headers' in served ? served.headers(row) : Effect.succeed(Record.empty<string, string>());
                                return { url: new URL(served.path, `http://${Host.formatHostPort(at)}`), headers };
                            }),
                            presence: client.instances.changes.pipe(
                                Stream.map(ports),
                                Stream.changesWith(Result.makeEquivalence(Option.makeEquivalence(Array.makeEquivalence(Equivalence.Number)), Function.constTrue)),
                                Stream.tap((read) => Result.match(read, { onSuccess: () => Effect.void, onFailure: (failure) => Effect.logWarning(`${row.name} listening ports unread, its MCP server kept as last seen`, failure) })),
                                Stream.filterMap(Function.identity),
                                Stream.map(Function.flow(host, Option.isSome)),
                            ),
                            onCall: ToolCall.use(({ returnEarly }) => Target.blocking(row.name, (instances) => Array.head(instances.of(row).here)).pipe(Effect.provideService(AutomationClient, client), Effect.flatMap(returnEarly))),
                        });
                    }),
                ),
                Stream.switchMap((upstreams) => Array.match(upstreams, { onEmpty: () => Stream.succeed([]), onNonEmpty: (held) => Stream.map(Stream.zipLatestAll(...Array.map(held, Stream.prepend([Array.empty()]))), Array.flatten) })),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationMcpServers };
