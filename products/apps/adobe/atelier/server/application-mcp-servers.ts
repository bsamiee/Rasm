import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Upstream } from '@rasm/mcp/upstream';
import { Array, Effect, Option, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Host } from 'effect/net';
import { Applications } from '#/applications';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SERVERS = Record.fromIterableWith(
    Record.values(products).filter((product) => 'server' in product),
    ({ code, host, server }) => [code, { prefix: `${host}_`, ...server }],
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const combine = <A, R>(streams: readonly Stream.Stream<readonly A[], never, R>[]) => Array.match(streams, { onEmpty: () => Stream.succeed([]), onNonEmpty: (open) => Stream.map(Stream.zipLatestAll(...open), Array.flatten) });
const sameRelease = Schema.toEquivalence(ApplicationCatalog.Application.mapFields(Struct.pick(['url', 'identifier', 'product', 'name', 'channel', 'version', 'build'])));

const ApplicationMcpServers = {
    instruction: `A running application's own MCP server adds its tools under its prefix, one of ${new Intl.ListFormat('en', { style: 'narrow' }).format(Record.values(SERVERS).map(({ prefix }) => prefix))}.`,

    upstreams: Stream.unwrap(
        Effect.gen(function* () {
            const [{ changes, byBundle }, { instances }, { returnEarly }, bind] = yield* Effect.all([ApplicationCatalog, AutomationClient, Target, Applications.bind]);
            const configured = Stream.map(changes, (entries) => Array.flatMapNullishOr(entries, (application) => UndefinedOr.map(SERVERS[application.product], (server) => ({ application, server }))));

            return Stream.changesWith(
                configured,
                Array.makeEquivalence((left, right) => sameRelease(left.application, right.application)),
            ).pipe(
                Stream.switchMap((applications) =>
                    combine(
                        applications.map(({ application, server }) => {
                            const addressOf = ({ listeningPorts }: Instance, previous?: Host.HostPort) => Result.match(listeningPorts, { onFailure: () => Option.fromUndefinedOr(previous), onSuccess: (ports) => Array.findFirst(server.hosts, ({ port }) => ports.includes(port)) });

                            const offer = ([instance, address]: readonly [Instance['instance'], Host.HostPort]) =>
                                Stream.unwrap(
                                    Effect.gen(function* () {
                                        const scope = yield* Effect.scope;
                                        const url = new URL(server.path, `http://${Host.formatHostPort(address)}`);
                                        const label = `${server.path} in ${application.name} (${instance})`;

                                        const owner = Effect.gen(function* () {
                                            const [catalog, listed] = yield* Effect.all([byBundle, instances.get]);
                                            const current = catalog[application.url.href];
                                            const running = listed.ofApplication(application).sameBundle.find((row) => row.instance === instance);
                                            const claimed = listed.running.some((row) => row.instance !== instance && Result.isSuccess(row.listeningPorts) && row.listeningPorts.success.includes(address.port));
                                            return yield* !claimed && scope.state._tag !== 'Closed' && current !== undefined && sameRelease(application, current) && running !== undefined && Option.contains(addressOf(running, address), address)
                                                ? Effect.as(Effect.annotateCurrentSpan({ port: address.port, listener: Result.isSuccess(running.listeningPorts) ? 'observed' : 'lastObserved' }), running)
                                                : Effect.fail(AutomationError.of({ _tag: 'undelivered' }, label));
                                        });

                                        const headers = 'headers' in server ? server.headers(application) : Effect.succeed({});
                                        return Upstream.http({
                                            peer: { application: application.url, instance },
                                            key: `${url.href} for ${instance}`,
                                            label,
                                            prefix: server.prefix,
                                            endpoint: Effect.flatMap(headers, (values) => Effect.as(owner, { url, headers: values })),
                                            onCall: returnEarly(application, instance),
                                        }).pipe(Stream.map(Array.map((source) => bind(source, owner))));
                                    }),
                                );

                            return instances.changes.pipe(
                                Stream.mapAccum(
                                    () => new Map<Instance['instance'], Host.HostPort>(),
                                    (before, listed) => {
                                        const owners = new Map(Array.getSomes(listed.ofApplication(application).sameBundle.map((row) => Option.map(addressOf(row, before.get(row.instance)), (address) => [row.instance, address] as const))));
                                        return [owners, [owners]] as const;
                                    },
                                ),
                                Stream.changes,
                                Stream.switchMap((owners) => combine(owners.entries().map(offer).toArray())),
                            );
                        }),
                    ),
                ),
            );
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationMcpServers };
