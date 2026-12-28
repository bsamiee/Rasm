import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Upstream } from '@rasm/mcp/upstream';
import { Array, Effect, Equivalence, Option, Record, Result, Stream, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { Host } from 'effect/net';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SERVERS = Record.fromIterableWith(
    Record.values(products).filter((product) => 'server' in product),
    ({ code, host, server }) => [code, { prefix: `${host}_`, ...server }],
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const combine = <A, R>(streams: readonly Stream.Stream<readonly A[], never, R>[]) =>
    Array.match(streams, { onEmpty: () => Stream.succeed([]), onNonEmpty: (open) => Stream.map(Stream.zipLatestAll(...Array.map(open, Stream.prepend([Array.empty<A>()]))), Array.flatten) });

const ApplicationMcpServers = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${new Intl.ListFormat('en', { style: 'narrow' }).format(Record.values(SERVERS).map(({ prefix }) => prefix))}.`,
    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ changes }, client, { currentOption, returnEarly }] = yield* Effect.all([ApplicationCatalog, AutomationClient, Target]);
            return changes.pipe(
                Stream.map(Array.filterMap((application) => Result.map(Result.fromNullishOr(SERVERS[application.product], () => undefined), (server) => ({ application, server })))),
                Stream.changesWith(Array.makeEquivalence(Equivalence.mapInput(Equivalence.Struct({ url: Equivalence.mapInput(Equivalence.String, (url: URL) => url.href), version: Option.makeEquivalence(Equivalence.String), build: Option.makeEquivalence(Equivalence.String) }), Struct.get('application')))),
                Stream.switchMap((applications) =>
                    combine(applications.map(({ application, server }) =>
                        client.instances.changes.pipe(
                            Stream.mapAccum(
                                () => new Map<Instance['instance'], string>(),
                                (before, listed) => {
                                    const owners = Array.filterMap(listed.ofApplication(application).sameBundle, ({ instance, listeningPorts }) =>
                                        Result.match(listeningPorts, {
                                            onFailure: () => Result.fromNullishOr(before.get(instance), () => undefined),
                                            onSuccess: (ports) => Result.fromOption(Option.map(Array.findFirst(server.hosts, ({ port }) => ports.includes(port)), Host.formatHostPort), () => undefined),
                                        }).pipe(Result.map((address) => [instance, address] as const)),
                                    );
                                    return [new Map(owners), [owners]] as const;
                                },
                            ),
                            Stream.changes,
                            Stream.switchMap((owners) =>
                                combine(owners.map(([instance, address]) => {
                                    const url = new URL(server.path, `http://${address}`);
                                    const label = `${server.path} in ${application.name} (${instance})`;
                                    return Upstream.http({
                                        peer: { application: application.url, instance },
                                        key: `${url.href} for ${instance}`,
                                        label,
                                        prefix: server.prefix,
                                        endpoint: Effect.map('headers' in server ? server.headers(application) : Effect.succeed({}), (headers) => ({ url, headers })),
                                        onCall: returnEarly(application, instance),
                                    }).pipe(
                                        Stream.map(Array.map((source) => new Upstream({
                                            ...source,
                                            callTool: (name, args) =>
                                                Effect.flatMap(Effect.all([currentOption, client.instances.get]), ([target, listed]) =>
                                                    listed.isRunning(instance) && !Option.exists(target, (selected) => selected.application.url.href === application.url.href && selected.instance !== instance)
                                                        ? source.callTool(name, args)
                                                        : Effect.fail(McpSchema.InvalidParams.make({ message: `${label}: select its running process to call this server` })),
                                                ),
                                        }))),
                                    );
                                })),
                            ),
                        ),
                    )),
                ),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationMcpServers };
