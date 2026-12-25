import type { OriginPolicy } from '@rasm/http/policy/origin';
import { Array, Cause, Context, Data, Deferred, Effect, Function, Number, Option, type Predicate, Record, Ref, Schedule, type Schema, Scope, Stream, Struct, TxSubscriptionRef } from 'effect';
import { HttpRouter, type HttpServerError, HttpServerRequest, HttpServerRespondable, HttpServerResponse, HttpStatus, Url, UrlParams } from 'effect/http';
import { type Rpc, RpcClient, type RpcClientError, RpcGroup, type RpcSerialization, type RpcServer } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { Duplex } from '#/transport/duplex';
import { Peer } from '#/transport/peer';

// --- [VALUES] --------------------------------------------------------------------------

const supersededClose = new Socket.CloseEvent(4000, 'superseded by newer peer of its key');

// --- [TYPES] ---------------------------------------------------------------------------

interface ListenOptions<Rpcs extends Rpc.Any, Identity, RI, EA, RA, EC, RC, Client> extends Pick<Parameters<typeof Duplex.make<never, Rpcs>>[0], 'client' | 'pingInterval' | 'pingTimeout' | 'onPingTimeout'> {
    readonly path: HttpRouter.PathInput;
    readonly identity?: { readonly schema: Schema.ConstraintCodec<Identity, Record.ReadonlyRecord<string, string | readonly string[] | undefined>, RI, unknown>; readonly key: (identity: NoInfer<Identity>) => string } | undefined;
    readonly origin?: OriginPolicy | undefined;
    readonly authorize?: ((request: HttpServerRequest.HttpServerRequest) => Effect.Effect<void, EA, RA | HttpRouter.Provided>) | undefined;
    readonly transformClient?: ((client: NoInfer<RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>>, peer: { readonly key: string; readonly identity: NoInfer<Identity> }) => Client) | undefined;
    readonly onConnection?: ((peer: NoInfer<Peer<Rpcs, Identity, Client>>) => Effect.Effect<void, EC, RC | Scope.Scope>) | undefined;
}
type ListenServices<Rpcs extends Rpc.Any, R> = Scope.Scope | HttpRouter.HttpRouter | RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | R | HttpRouter.Request.From<'Error', HttpServerError.HttpServerError | Schema.SchemaError>;

class PeerRegistry<Rpcs extends Rpc.Any, Identity = undefined, Client = RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>> extends Data.Class<{ readonly current: Effect.Effect<readonly Peer<Rpcs, Identity, Client>[]>; readonly changes: Stream.Stream<readonly Peer<Rpcs, Identity, Client>[]> }> {
    // --- [LISTENING]

    static make<Rpcs extends Rpc.Any, Identity = undefined, RI = never, EA = never, RA = never, EC = never, RC = never, Client = RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>>(
        group: RpcGroup.RpcGroup<Rpcs>,
        options: ListenOptions<Rpcs, Identity, RI, EA, RA, EC, RC, Client>,
    ): Effect.Effect<PeerRegistry<Rpcs, Identity, Client>, never, ListenServices<Rpcs, RI | Exclude<RA, HttpRouter.Provided> | Exclude<RC, Scope.Scope>>>;
    static make<Rpcs extends Rpc.Any, Identity, RI, EA, RA, EC, RC>(
        group: RpcGroup.RpcGroup<Rpcs>,
        { path, identity, origin, authorize = () => Effect.void, onConnection = () => Effect.void, transformClient = Function.identity, ...options }: ListenOptions<Rpcs, Identity | undefined, RI, EA, RA, EC, RC, RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>>,
    ): Effect.Effect<PeerRegistry<Rpcs, Identity | undefined>, never, ListenServices<Rpcs, RI | RA | RC>> {
        return Effect.gen(function* () {
            const [router, peers, count, services] = yield* Effect.all([HttpRouter.HttpRouter, TxSubscriptionRef.make<Record.ReadonlyRecord<string, Peer<Rpcs, Identity | undefined>>>({}), Ref.make(0), Effect.context<RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RI | RA | RC>()]);
            const current = peers.pipe(TxSubscriptionRef.get, Effect.map(Record.values));
            const identify =
                identity === undefined
                    ? count.pipe(
                          Ref.updateAndGet(Number.increment),
                          Effect.map((id) => ({ key: `${id}`, identity: undefined })),
                      )
                    : Effect.map(HttpServerRequest.schemaSearchParams(identity.schema), (decodedIdentity) => ({ key: identity.key(decodedIdentity), identity: decodedIdentity }));
            const accept = Effect.gen(function* () {
                const [request, identification, params, scope, connectedPeer] = yield* Effect.all([HttpServerRequest.HttpServerRequest, identify, HttpServerRequest.ParsedSearchParams, Effect.scope, Deferred.make<Peer<Rpcs, Identity | undefined>>()]);
                yield* Effect.annotateLogsScoped({ peer: identification.key });
                const onConnect = Effect.gen(function* () {
                    const peer = yield* Deferred.await(connectedPeer);
                    const previous = yield* TxSubscriptionRef.modify(peers, (peersByKey) => [Record.get(peersByKey, peer.key), Record.set(peersByKey, peer.key, peer)]);
                    yield* Effect.logDebug('peer connected');
                    yield* onConnection(peer).pipe(Effect.ignoreCause({ log: 'Unhandled', message: 'PeerRegistry onConnection failed' }), Effect.provideService(Scope.Scope, scope), Effect.forkIn(scope, { startImmediately: true }));
                    yield* Effect.forEach(Option.toArray(previous), ({ disconnect }) => Effect.andThen(disconnect(supersededClose), Effect.logInfo('peer replaced by a newer one of its key')), { discard: true });
                });
                const onDisconnect = Effect.flatMap(Deferred.await(connectedPeer), (peer) =>
                    Effect.andThen(
                        TxSubscriptionRef.update(peers, (peersByKey) => (peersByKey[peer.key] === peer ? Record.remove(peersByKey, peer.key) : peersByKey)),
                        Effect.logDebug('peer disconnected'),
                    ),
                );
                const { client, closed, disconnect } = yield* Duplex.make({ ...options, local: RpcGroup.make(), remote: group, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideServiceEffect(Socket.Socket, request.upgrade), Effect.provideService(RpcClient.ConnectionHooks, { onConnect, onDisconnect }));
                yield* Deferred.succeed(connectedPeer, new Peer({ ...identification, client: transformClient(client, identification), requests: new Set(Array.ensure(params['requests'] ?? [])), disconnect }));
                yield* closed;
                return HttpServerResponse.empty();
            }).pipe(Effect.scoped);
            yield* Effect.addFinalizer(() =>
                Effect.flatMap(
                    current,
                    Effect.forEach(({ disconnect }) => disconnect(new Socket.CloseEvent(1001, 'server shutting down')), { discard: true, concurrency: 'unbounded' }),
                ),
            );
            yield* router.add(
                'GET',
                path,
                (origin?.checkUpgrade() ?? Effect.void).pipe(
                    Effect.andThen(Effect.flatMap(HttpServerRequest.HttpServerRequest, authorize)),
                    Effect.matchEffect({ onFailure: (failure) => HttpServerRespondable.toResponseOrElse(failure, HttpServerResponse.empty({ status: HttpStatus.fromLiteral('Forbidden') })), onSuccess: () => accept }),
                    Effect.updateContext((context: Context.Context<HttpRouter.Provided>) => Context.merge(services, context)),
                ),
            );
            return new PeerRegistry({ current, changes: peers.pipe(TxSubscriptionRef.changesStream, Stream.map(Record.values)) });
        });
    }

    get(key: string): Effect.Effect<Option.Option<Peer<Rpcs, Identity, Client>>> {
        return Effect.map(
            this.current,
            Array.findFirst((peer) => peer.key === key),
        );
    }

    waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Client>>): Effect.Effect<Peer<Rpcs, Identity, Client>> {
        return this.changes.pipe(Stream.flattenIterable, Stream.filter(match), Stream.runHead, Effect.flatMap(Option.match({ onNone: () => Effect.never, onSome: Effect.succeed })));
    }

    // --- [DIALING]

    static readonly dial = Effect.fnUntraced(function* <Served extends Rpc.Any, E = never, R = never>(
        group: RpcGroup.RpcGroup<Served>,
        {
            url,
            identity = Effect.succeed({}),
            retryPolicy = Schedule.spaced('1 second'),
            socket,
            server,
        }: { readonly url: URL; readonly identity?: Effect.Effect<UrlParams.Input, E, R> | undefined; readonly retryPolicy?: Schedule.Schedule<unknown, Socket.SocketError> | undefined; readonly socket?: Parameters<typeof Socket.makeWebSocket>[1]; readonly server?: Parameters<typeof RpcServer.make<Served>>[1] },
    ) {
        const [unidentified, reportedFailure, address, services] = yield* Effect.all([Deferred.make<never, E>(), Ref.make(''), Ref.make(url), Effect.context<R>()]);
        const { reader, writer } = yield* Socket.makeWebSocket(Effect.map(Ref.get(address), Struct.get('href')), socket);
        const identify = identity.pipe(
            Effect.catchCause((cause) => Effect.andThen(Deferred.failCause(unidentified, cause), Effect.never)),
            Effect.flatMap((params) =>
                Ref.set(
                    address,
                    Url.modifyUrlParams(url, (urlParams) => urlParams.pipe(UrlParams.setAll(params), UrlParams.remove('requests'), UrlParams.appendAll({ requests: Array.fromIterable(group.requests.keys()) }))),
                ),
            ),
            Effect.provideContext(services),
        );
        const retrySchedule = retryPolicy.pipe(
            Schedule.while(({ input }) => !isSuperseded(input)),
            Schedule.tap(
                Effect.fnUntraced(function* ({ input }) {
                    const failure = input.pipe(Cause.fail, Cause.pretty);
                    const previous = yield* Ref.getAndSet(reportedFailure, failure);
                    const { level, outcome } = input.reason._tag === 'SocketCloseError' ? ({ level: 'Debug', outcome: 'closed' } as const) : ({ level: 'Error', outcome: 'failed' } as const);
                    yield* previous === failure ? Effect.void : Effect.logWithLevel(level)(`${url.href}: peer connection ${outcome}, dialing again`, failure);
                }),
            ),
        );
        const { closed } = yield* Duplex.make({ local: group, remote: RpcGroup.make(), server: { disableFatalDefects: true, ...server }, retryPolicy: retrySchedule }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader: Effect.andThen(identify, reader), writer })));
        yield* closed.pipe(Effect.raceFirst(Deferred.await(unidentified)), Effect.filterOrFail(isSuperseded, Function.identity));
    }, Effect.scoped);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSuperseded = ({ reason }: Socket.SocketError) => reason._tag === 'SocketCloseError' && reason.code === supersededClose.code;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PeerRegistry };
