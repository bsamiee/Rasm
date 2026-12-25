import type { OriginPolicy } from '@rasm/http/policy/origin';
import { Array, Cause, Context, Data, Deferred, type Duration, Effect, Latch, Number, Option, type Predicate, Record, Ref, Schedule, type Schema, type Scope, Stream, TxSubscriptionRef } from 'effect';
import { HttpRouter, type HttpServerError, HttpServerRequest, HttpServerRespondable, HttpServerResponse, HttpStatus, Url, UrlParams } from 'effect/http';
import { NetAddress } from 'effect/net';
import { type Rpc, RpcClient, type RpcGroup, type RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { makeClient } from '#/make-client';
import { Peer } from '#/transport/peer';
import { makeSocketProtocol } from '#/transport/socket-protocol';

// --- [VALUES] --------------------------------------------------------------------------

const superseded = new Socket.CloseEvent(4000, 'superseded by newer peer of its key');

// --- [TYPES] ---------------------------------------------------------------------------

interface ListenOptions<Rpcs extends Rpc.Any, Identity, RI, EA, RA, EC, RC> extends Pick<NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>, 'pingInterval' | 'pingTimeout' | 'onPingTimeout'> {
    readonly path: HttpRouter.PathInput;
    readonly identity?: { readonly schema: Schema.ConstraintCodec<Identity, Record.ReadonlyRecord<string, string | readonly string[] | undefined>, RI, unknown>; readonly key: (identity: NoInfer<Identity>) => string } | undefined;
    readonly origin?: OriginPolicy | undefined;
    readonly authorize?: ((request: HttpServerRequest.HttpServerRequest) => Effect.Effect<void, EA, RA | HttpRouter.Provided>) | undefined;
    readonly onConnection?: ((peer: Peer<Rpcs, NoInfer<Identity>>) => Effect.Effect<void, EC, RC | Scope.Scope>) | undefined;
    readonly client?: Omit<NonNullable<Parameters<typeof makeClient>[1]>, 'circuitBreaker'> | undefined;
}
type ListenServices<Rpcs extends Rpc.Any, R> = Scope.Scope | HttpRouter.HttpRouter | RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | R | HttpRouter.Request.From<'Error', HttpServerError.HttpServerError | Schema.SchemaError>;

class Peers<Rpcs extends Rpc.Any, Identity = undefined> extends Data.Class<{ readonly current: Effect.Effect<readonly Peer<Rpcs, Identity>[]>; readonly changes: Stream.Stream<readonly Peer<Rpcs, Identity>[]> }> {
    // --- [LISTENING]

    static make<Rpcs extends Rpc.Any, Identity = undefined, RI = never, EA = never, RA = never, EC = never, RC = never>(
        group: RpcGroup.RpcGroup<Rpcs>,
        options: ListenOptions<Rpcs, Identity, RI, EA, RA, EC, RC>,
    ): Effect.Effect<Peers<Rpcs, Identity>, never, ListenServices<Rpcs, RI | Exclude<RA, HttpRouter.Provided> | Exclude<RC, Scope.Scope>>>;
    static make<Rpcs extends Rpc.Any, Identity, RI, EA, RA, EC, RC>(
        group: RpcGroup.RpcGroup<Rpcs>,
        { path, identity, origin, authorize = () => Effect.void, onConnection = () => Effect.void, client: clientOptions, ...pings }: ListenOptions<Rpcs, Identity | undefined, RI, EA, RA, EC, RC>,
    ): Effect.Effect<Peers<Rpcs, Identity | undefined>, never, ListenServices<Rpcs, RI | RA | RC>> {
        return Effect.gen(function* () {
            const [router, peers, count, services] = yield* Effect.all([HttpRouter.HttpRouter, TxSubscriptionRef.make<Record.ReadonlyRecord<string, Peer<Rpcs, Identity | undefined>>>({}), Ref.make(0), Effect.context<RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RI | RA | RC>()]);
            const current = peers.pipe(TxSubscriptionRef.get, Effect.map(Record.values));
            const identify =
                identity === undefined
                    ? count.pipe(
                          Ref.updateAndGet(Number.increment),
                          Effect.map((id) => ({ key: `${id}`, identity: undefined })),
                      )
                    : Effect.map(HttpServerRequest.schemaSearchParams(identity.schema), (read) => ({ key: identity.key(read), identity: read }));
            const accept = Effect.gen(function* () {
                const [request, identified, params] = yield* Effect.all([HttpServerRequest.HttpServerRequest, identify, HttpServerRequest.ParsedSearchParams]);
                yield* Effect.annotateLogsScoped(params);
                const [socket, opened, closing, unlisted] = yield* Effect.all([request.upgrade, Deferred.make<boolean>(), Latch.make(), Latch.make(true)]);
                const { protocol, writer, ended } = yield* makeSocketProtocol(socket, { ...pings, retryPolicy: Schedule.recurs(0) }).pipe(
                    Effect.provideService(RpcClient.ConnectionHooks, { onConnect: Deferred.succeed(opened, true), onDisconnect: Deferred.succeed(opened, false).pipe(Effect.andThen(closing.open), Effect.andThen(unlisted.await)) }),
                );
                const client = yield* makeClient(group, clientOptions).pipe(Effect.provideService(RpcClient.Protocol, protocol));
                const peer = new Peer({ ...identified, client, requests: new Set(Array.ensure(params['requests'] ?? [])), disconnect: (close = new Socket.CloseEvent()) => Effect.ignore(writer.write(close)) });
                yield* Effect.acquireUseRelease(
                    Effect.andThen(
                        unlisted.close,
                        TxSubscriptionRef.modify(peers, (held) => [Record.get(held, peer.key), Record.set(held, peer.key, peer)]),
                    ),
                    (previous) =>
                        Effect.suspend(() => onConnection(peer)).pipe(
                            Effect.ignoreCause({ log: 'Unhandled', message: 'Peers onConnection failed' }),
                            Effect.andThen(Effect.never),
                            Effect.scoped,
                            Effect.forkScoped({ startImmediately: true }),
                            Effect.andThen(Effect.logDebug('peer connected')),
                            Effect.andThen(
                                previous.pipe(
                                    Option.toArray,
                                    Effect.forEach(({ disconnect }) => Effect.andThen(disconnect(superseded), Effect.logInfo('peer replaced by a newer one of its key')), { discard: true }),
                                ),
                            ),
                            Effect.andThen(closing.await),
                        ),
                    () => TxSubscriptionRef.update(peers, (held) => (held[peer.key] === peer ? Record.remove(held, peer.key) : held)).pipe(Effect.andThen(Effect.logDebug('peer disconnected')), Effect.andThen(unlisted.open)),
                ).pipe(Effect.when(Deferred.await(opened)));
                yield* ended;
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
            return new Peers({ current, changes: peers.pipe(TxSubscriptionRef.changesStream, Stream.map(Record.values)) });
        });
    }

    get(key: string): Effect.Effect<Option.Option<Peer<Rpcs, Identity>>> {
        return Effect.map(
            this.current,
            Array.findFirst((peer) => peer.key === key),
        );
    }

    waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity>>): Effect.Effect<Peer<Rpcs, Identity>> {
        return this.changes.pipe(Stream.flattenIterable, Stream.filter(match), Stream.runHead, Effect.flatMap(Option.match({ onNone: () => Effect.never, onSome: Effect.succeed })));
    }

    // --- [DIALING]

    static readonly serve = Effect.fnUntraced(function* <Served extends Rpc.Any, E = never, R = never>(
        group: RpcGroup.RpcGroup<Served>,
        {
            url,
            identity = Effect.succeed({}),
            redial = '1 second',
            socket: socketOptions,
            server: serverOptions,
        }: {
            readonly url: URL;
            readonly identity?: Effect.Effect<UrlParams.Input, E, R> | undefined;
            readonly redial?: Duration.Input | Schedule.Schedule<unknown, Socket.SocketError> | undefined;
            readonly socket?: Parameters<typeof Socket.makeWebSocket>[1];
            readonly server?: Parameters<typeof RpcServer.make<Served>>[1];
        },
    ) {
        const [ended, reported, services] = yield* Effect.all([Deferred.make<void, E | Socket.SocketError>(), Ref.make(''), Effect.context<R | Socket.WebSocketConstructor>()]);
        const report = (cause: Cause.Cause<unknown>) => {
            const failure = Cause.pretty(cause);
            return Effect.logError(`${url.href}: peer connection failed, dialing again`, failure).pipe(
                Effect.when(
                    reported.pipe(
                        Ref.getAndSet(failure),
                        Effect.map((previous) => previous !== failure),
                    ),
                ),
            );
        };
        const connect = Effect.fnUntraced(function* <A, X, Y>(handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
            const params = yield* identity.pipe(
                Effect.onError((cause) => Deferred.failCause(ended, cause)),
                Effect.orDie,
            );
            const { href } = Url.modifyUrlParams(url, (stated) => stated.pipe(UrlParams.setAll(params), UrlParams.remove('requests'), UrlParams.appendAll({ requests: Array.fromIterable(group.requests.keys()) })));
            const { reader, writer } = yield* Socket.makeWebSocket(href, socketOptions);
            const [{ pull, upgrade }, replaced] = yield* Effect.all([reader, Ref.make(false)]);
            const watched = Effect.tapError(pull, ({ reason }) => Ref.set(replaced, reason._tag === 'SocketCloseError' && reason.code === superseded.code));
            yield* handler(Socket.make({ reader: Effect.succeed({ pull: watched, upgrade }), writer })).pipe(Effect.matchCauseEffect({ onFailure: report, onSuccess: () => Effect.andThen(Ref.set(reported, ''), Effect.logDebug(`${url.href}: peer connection closed`)) }));
            return yield* Ref.get(replaced);
        }, Effect.scoped);
        const server = SocketServer.SocketServer.of({
            address: NetAddress.inetAddressUnsafe(NetAddress.ipv4Unspecified, 0),
            run: (handler) =>
                connect(handler).pipe(
                    Effect.retry((Schedule.isSchedule(redial) ? redial : Schedule.spaced(redial)).pipe(Schedule.tap(({ input }) => input.pipe(Cause.fail, report)))),
                    Effect.repeat({ until: (replaced) => replaced }),
                    Effect.asVoid,
                    Deferred.into(ended),
                    Effect.andThen(Effect.never),
                    Effect.provide(services),
                ),
        });
        const protocol = yield* Effect.provideService(RpcServer.makeProtocolSocketServer, SocketServer.SocketServer, server);
        return yield* RpcServer.make(group, { disableFatalDefects: true, ...serverOptions }).pipe(Effect.provideService(RpcServer.Protocol, protocol), Effect.raceFirst(Deferred.await(ended)));
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Peers };
