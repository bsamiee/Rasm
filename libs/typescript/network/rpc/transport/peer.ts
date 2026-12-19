import { HttpSecurityError } from '@rasm/http/errors';
import { Problem } from '@rasm/http/message/problem';
import type { OriginPolicy } from '@rasm/http/policy/origin';
import { Array, Cause, Context, Deferred, Duration, Effect, Equivalence, Exit, Function, Iterable, Latch, Layer, Match, Number, Option, pipe, Predicate, Record, Ref, Schedule, Schema, Scope, Stream, Struct, TxRef, TxSubscriptionRef } from 'effect';
import { Headers, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerRespondable, HttpServerResponse, HttpStatus, Url, UrlParams } from 'effect/http';
import { NetAddress } from 'effect/net';
import { type Rpc, RpcClient, type RpcClientError, type RpcGroup, type RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { RpcError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface Peer<Rpcs extends Rpc.Any, Identity = undefined, Flatten extends boolean = false> {
    readonly key: string;
    readonly identity: Identity;
    readonly requests: ReadonlySet<string>;
    readonly client: Flatten extends true ? RpcClient.RpcClient.Flat<Rpcs, RpcClientError.RpcClientError> : RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>;
    readonly serves: <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) => boolean;
    readonly disconnect: (close?: Socket.CloseEvent) => Effect.Effect<void>;
}
type ListenBase<Rpcs extends Rpc.Any, Identity, Flatten extends boolean, EAuth = never, RAuth = never, EConnect = never, EDisconnect = never> = Omit<NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>, 'retryPolicy' | 'retryTransientErrors' | 'onTransientError'> &
    Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & {
        readonly flatten?: Flatten | undefined;
        readonly path: HttpRouter.PathInput;
        readonly origin?: OriginPolicy | undefined;
        readonly authorize?: ((request: HttpServerRequest.HttpServerRequest) => Effect.Effect<void, EAuth, RAuth | HttpRouter.Provided>) | undefined;
        readonly onConnect?: ((peer: NoInfer<Peer<Rpcs, Identity, Flatten>>) => Effect.Effect<void, EConnect>) | undefined;
        readonly onDisconnect?: ((peer: NoInfer<Peer<Rpcs, Identity, Flatten>>) => Effect.Effect<void, EDisconnect>) | undefined;
    };
interface ListenIdentified<Rpcs extends Rpc.Any, Identity, RD, Flatten extends boolean, EAuth = never, RAuth = never, EConnect = never, EDisconnect = never> extends ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth, EConnect, EDisconnect> {
    readonly peer: Schema.ConstraintCodec<Identity, Record.ReadonlyRecord<string, string | readonly string[] | undefined>, RD, unknown>;
    readonly key: (identity: NoInfer<Identity>) => string;
}
interface Listener<Rpcs extends Rpc.Any, Identity, Flatten extends boolean> {
    readonly peers: Effect.Effect<readonly Peer<Rpcs, Identity, Flatten>[]>;
    readonly changes: Stream.Stream<readonly Peer<Rpcs, Identity, Flatten>[]>;
    readonly get: (key: string) => Effect.Effect<Option.Option<Peer<Rpcs, Identity, Flatten>>>;
    readonly waitFor: { (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>): Effect.Effect<Peer<Rpcs, Identity, Flatten>>; (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError> };
}
type RouteRequirements<Rpcs extends Rpc.Any, RD = never, EI = never, RAuth = never> = HttpRouter.HttpRouter | RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RD | RAuth | HttpRouter.Request.From<'Error', HttpServerError.HttpServerError | EI>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUPERSEDED = new Socket.CloseEvent(4000, 'superseded by newer peer of its key');
const GOING_AWAY = new Socket.CloseEvent(1001, 'server shutting down');
const CLOSED = new Socket.CloseEvent();
// --- [OPERATIONS] ----------------------------------------------------------------------

const isHttpSecurityError = Schema.is(HttpSecurityError);
const isRpcError = Schema.is(RpcError);

const serves =
    <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) =>
    ({ requests }: { readonly requests: ReadonlySet<string> }) =>
        !Iterable.some(group.requests.keys(), (tag) => !requests.has(tag));

const runPeerHook = <T, EHook>(name: string, hook: (value: T) => Effect.Effect<void, EHook>, value: T): Effect.Effect<void> => Effect.suspend(() => hook(value)).pipe(Effect.catchCauseIf(Cause.hasInterruptsOnly, Function.constant(Effect.void)), Effect.ignoreCause({ log: 'Unhandled', message: `Peer ${name} failed` }));

const connect = Effect.fnUntraced(
    function* <A, X, Y>(href: string, options: NonNullable<Parameters<typeof Socket.makeWebSocket>[1]>, handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
        const { reader, writer } = yield* Socket.makeWebSocket(href, options);
        const [opened, superseded] = yield* Effect.all([Effect.mapError(reader, (error) => (error.reason._tag === 'SocketOpenError' ? error : Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause: error }) }))), Ref.make(false)]);
        const pull = Effect.tapError(opened.pull, ({ reason }) => Ref.set(superseded, reason._tag === 'SocketCloseError' && reason.code === SUPERSEDED.code));
        yield* handler(Socket.make({ reader: Effect.succeed({ ...opened, pull }), writer }));
        return yield* Ref.get(superseded);
    },
    Effect.scoped,
    Effect.exit,
);

const upgradePeer = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, EAuth, RAuth, EConnect, EDisconnect, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
    { links, identify }: { readonly links: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>; readonly identify: Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD> },
) {
    const [request, { key, identity }, params, scope] = yield* Effect.all([HttpServerRequest.HttpServerRequest, identify, HttpServerRequest.ParsedSearchParams, Effect.scope]);
    const [socket, made, state, ended] = yield* Effect.all([request.upgrade, Deferred.make<Peer<Rpcs, Identity, Flatten>>(), TxRef.make<{ readonly _tag: 'Pending' } | { readonly _tag: 'Connected'; readonly peer: Peer<Rpcs, Identity, Flatten> } | { readonly _tag: 'Disconnected' }>({ _tag: 'Pending' }), Latch.make()]);
    const { onConnect, onDisconnect } = options;
    const connectionHook = onConnect === undefined ? undefined : { run: onConnect, scope: yield* Scope.fork(scope) };
    const writer = yield* socket.writer;
    const requests: ReadonlySet<string> = new Set(Array.ensure(params['requests'] ?? []));
    const hooks = {
        onConnect: Effect.gen(function* () {
            const entry = yield* Deferred.await(made);
            const claimed = yield* TxSubscriptionRef.modify(links, (held) => [Record.get(held, key), Record.set(held, key, entry)]).pipe(Effect.tap(TxRef.set(state, { _tag: 'Connected', peer: entry })), Effect.when(TxRef.get(state).pipe(Effect.map((current) => current._tag === 'Pending'))), Effect.tx);
            yield* Option.match(claimed, {
                onNone: Function.constant(Effect.void),
                onSome: (previous) =>
                    Effect.logInfo('peer connected').pipe(
                        Effect.andThen(connectionHook === undefined ? Effect.void : runPeerHook('onConnect', connectionHook.run, entry).pipe(Effect.interruptible, Effect.forkIn(connectionHook.scope, { startImmediately: true }))),
                        Effect.andThen(() => Option.match(previous, { onNone: Function.constant(Effect.void), onSome: (superseded) => superseded.disconnect(SUPERSEDED) })),
                    ),
            });
        }),
        onDisconnect: Effect.gen(function* () {
            const removed = yield* TxRef.modify(state, (previous) => [previous._tag === 'Connected' ? Option.some(previous.peer) : Option.none(), { _tag: 'Disconnected' as const }]).pipe(
                Effect.tap((peer) => TxSubscriptionRef.update(links, (held) => (Option.exists(peer, (gone) => held[key] === gone) ? Record.remove(held, key) : held))),
                Effect.tx,
            );
            yield* Option.match(removed, {
                onNone: Function.constant(Effect.void),
                onSome: (peer) => (connectionHook === undefined ? Effect.void : Scope.close(connectionHook.scope, Exit.void)).pipe(Effect.andThen(Effect.logInfo('peer disconnected')), Effect.andThen(onDisconnect === undefined ? Effect.void : runPeerHook('onDisconnect', onDisconnect, peer))),
            });
            yield* ended.open;
        }),
    };
    const { pingInterval = Duration.infinity, pingTimeout, onPingTimeout, flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing } = options;
    const protocol = yield* RpcClient.makeProtocolSocket({ pingInterval, pingTimeout, onPingTimeout, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(RpcClient.ConnectionHooks, hooks), Effect.provideService(Socket.Socket, socket), Effect.annotateLogs(params));
    const client = yield* Effect.provideService(RpcClient.make(group, { flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing }), RpcClient.Protocol, protocol);
    yield* Deferred.succeed(made, { key, identity, requests, client, serves: (sub) => serves(sub)({ requests }), disconnect: (close = CLOSED) => Effect.ignore(writer.write(close)) });
    return yield* Effect.as(ended.await, HttpServerResponse.empty());
});

const register = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, EAuth, RAuth, EConnect, EDisconnect, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
    identify: (nextId: Effect.Effect<string>) => Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
) {
    const [router, links, counter, services, maybeScope] = yield* Effect.all([
        HttpRouter.HttpRouter,
        TxSubscriptionRef.make<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>({}),
        Ref.make(0),
        Effect.context<RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RD | RAuth>(),
        Effect.serviceOption(Scope.Scope),
    ]);
    yield* maybeScope.pipe(
        Option.map((scope) => Scope.addFinalizer(scope, TxSubscriptionRef.get(links).pipe(Effect.map(Record.values), Effect.flatMap(Effect.forEach((entry) => entry.disconnect(GOING_AWAY), { discard: true, concurrency: 'unbounded' }))))),
        Effect.transposeOption,
    );
    const { origin, authorize } = options;
    const nextId = counter.pipe(Ref.updateAndGet(Number.increment), Effect.map(String));
    const resolved = identify(nextId);
    yield* router.add(
        'GET',
        options.path,
        Effect.gen(function* () {
            const request = yield* HttpServerRequest.HttpServerRequest;
            return yield* (origin?.checkUpgrade() ?? Effect.void).pipe(
                Effect.andThen(() => authorize?.(request) ?? Effect.void),
                Effect.matchEffect({
                    onFailure: (failure) =>
                        Match.value<unknown>(failure).pipe(
                            Match.when(isHttpSecurityError, (error) => Effect.succeed(Problem.fromHttpSecurityError(error))),
                            Match.when(isRpcError, ({ reason, status }) => {
                                const response = Problem.blank(status, 'detail' in reason ? { detail: reason.detail } : undefined);
                                const delay = 'retryAfter' in reason ? reason.retryAfter : undefined;
                                return Effect.succeed(delay !== undefined && Duration.isFinite(delay) ? HttpServerResponse.setHeader(response, 'retry-after', pipe(delay, Headers.retryAfterDuration, Headers.formatRetryAfter)) : response);
                            }),
                            Match.orElse((other) => HttpServerRespondable.toResponseOrElse(other, HttpServerResponse.empty({ status: HttpStatus.fromLiteral('Forbidden') }))),
                        ),
                    onSuccess: () => upgradePeer(group, options, { links, identify: resolved }),
                }),
            );
        }).pipe(Effect.updateContext((context: Context.Context<HttpRouter.Provided>) => Context.merge(services, context))),
    );
    const current = TxSubscriptionRef.get(links);
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>): Effect.Effect<Peer<Rpcs, Identity, Flatten>>;
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError>;
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout?: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError> {
        const duration = Duration.fromInputUnsafe(timeout ?? Duration.infinity);
        const immediate = Duration.isLessThanOrEqualTo(duration, Duration.zero);
        const expires = () => RpcError.of({ _tag: 'DeadlineExceeded', duration: immediate ? Duration.zero : duration }, options.path);
        const found = current.pipe(Effect.map((held) => Record.findFirst(held, match).pipe(Option.map(([, entry]) => entry))));
        return immediate ? found.pipe(Effect.flatMap(Effect.fromOption(expires))) : found.pipe(Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: Function.constant(Effect.txRetry) })), Effect.tx, Effect.timeoutOrElse({ duration, orElse: expires }));
    }
    return { peers: current.pipe(Effect.map(Record.values)), changes: links.pipe(TxSubscriptionRef.changesStream, Stream.map(Record.values)), get: (key: string) => current.pipe(Effect.map(Record.get(key))), waitFor };
});

function listen<Rpcs extends Rpc.Any, Identity, RD, EAuth = never, RAuth = never, const Flatten extends boolean = false, EConnect = never, EDisconnect = never>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenIdentified<Rpcs, Identity, RD, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
): Effect.Effect<Listener<Rpcs, Identity, Flatten>, never, RouteRequirements<Rpcs, RD, Schema.SchemaError, RAuth>>;
function listen<Rpcs extends Rpc.Any, EAuth = never, RAuth = never, const Flatten extends boolean = false, EConnect = never, EDisconnect = never>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, undefined, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
): Effect.Effect<Listener<Rpcs, undefined, Flatten>, never, RouteRequirements<Rpcs, never, never, RAuth>>;
function listen<Rpcs extends Rpc.Any, Identity, RD, EAuth = never, RAuth = never, const Flatten extends boolean = false, EConnect = never, EDisconnect = never>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenIdentified<Rpcs, Identity, RD, Flatten, EAuth, RAuth, EConnect, EDisconnect> | ListenBase<Rpcs, undefined, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
): Effect.Effect<Listener<Rpcs, Identity, Flatten> | Listener<Rpcs, undefined, Flatten>, never, RouteRequirements<Rpcs, RD, Schema.SchemaError, RAuth>> {
    return 'peer' in options ? register(group, options, () => HttpServerRequest.schemaSearchParams(options.peer).pipe(Effect.map((identity) => ({ key: options.key(identity), identity })))) : register(group, options, (nextId) => Effect.map(nextId, (key) => ({ key, identity: undefined })));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Peer = {
    dial: <Rpcs extends Rpc.Any, E = never, R = never>(
        group: RpcGroup.RpcGroup<Rpcs>,
        {
            url,
            peer,
            redial = Duration.seconds(1),
            openTimeout,
            protocols,
            headers,
            highWaterMark,
            disableFatalDefects = true,
            ...serverOptions
        }: NonNullable<Parameters<typeof Socket.makeWebSocket>[1]> & NonNullable<Parameters<typeof RpcServer.layer>[1]> & { readonly url: URL; readonly peer?: Effect.Effect<UrlParams.Input, E, R> | undefined; readonly redial?: Duration.Input | Schedule.Schedule<unknown, Socket.SocketError> | undefined },
    ) => {
        const socketOptions = { openTimeout, protocols, headers, highWaterMark };
        const advertised = { requests: Array.fromIterable(group.requests.keys()) };
        const advertise = (params: UrlParams.UrlParams) =>
            UrlParams.appendAll(
                Struct.keys(advertised).reduce((held, name) => UrlParams.remove(held, name), params),
                advertised,
            );
        const target = peer === undefined ? Effect.succeed(Url.modifyUrlParams(url, advertise).href) : Effect.map(peer, (identity) => Url.modifyUrlParams(url, (params) => params.pipe(UrlParams.setAll(identity), advertise)).href);
        const { refusal, label } = Match.value(redial).pipe(
            Match.when(Schedule.isSchedule, (schedule) => ({ refusal: Schedule.toStep(schedule), label: 'per schedule' })),
            Match.orElse((input) => {
                const duration = Duration.fromInputUnsafe(input);
                return { refusal: duration.pipe(Schedule.spaced, Schedule.toStep), label: `in ${Duration.format(duration)}` };
            }),
        );
        const run = Effect.fnUntraced(
            function* <A, X, Y>(handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
                const schedule = Schedule.fromStep(
                    Option.none<Effect.Success<typeof refusal>>().pipe(
                        Ref.make,
                        Effect.map(
                            (current) => (now: number, input: Exit.Exit<boolean, X | Socket.SocketError>) =>
                                input.pipe(
                                    Exit.findErrorOption,
                                    Option.filter(Socket.isSocketError),
                                    Option.filter(({ reason }) => reason._tag === 'SocketOpenError'),
                                    Option.match({
                                        onNone: () => current.pipe(Ref.set(Option.none()), Effect.as([undefined, Duration.zero] satisfies [unknown, Duration.Duration])),
                                        onSome: (open) =>
                                            current.pipe(
                                                Ref.get,
                                                Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => Effect.tap(refusal, (step) => Ref.set(current, Option.some(step))) })),
                                                Effect.flatMap((step) => step(now, open)),
                                            ),
                                    }),
                                ),
                        ),
                    ),
                );
                const last = yield* Stream.fromEffectSchedule(
                    Effect.flatMap(target, (href) => connect(href, socketOptions, handler)),
                    schedule,
                ).pipe(
                    Stream.map((exit) => ({ superseded: Exit.isSuccess(exit) && exit.value, failure: exit.pipe(Exit.getCause, Option.filter(Predicate.not(Cause.hasInterruptsOnly)), Option.map(Cause.pretty)) })),
                    Stream.takeUntil(Struct.get('superseded')),
                    Stream.changesWith(Struct.makeEquivalence({ superseded: Equivalence.Boolean, failure: Option.makeEquivalence(Equivalence.String) })),
                    Stream.tap(({ failure }) =>
                        failure.pipe(
                            Option.map((cause) => Effect.logError(`${url.href}: peer failed, redial at once after a close, ${label} after a refusal`, cause)),
                            Effect.transposeOption,
                        ),
                    ),
                    Stream.runLast,
                );
                yield* Effect.logInfo(Option.exists(last, Struct.get('superseded')) ? `${url.href}: peer ended, newer peer of its key connected` : `${url.href}: peer ended, redial schedule exhausted`);
            },
            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons<never>(cause.reasons.filter(Cause.isInterruptReason))) : Effect.logError(`${url.href}: peer ended, peer identity failed`, cause))),
            Effect.andThen(Effect.never),
        );
        const server = Effect.map(Effect.context<R | Socket.WebSocketConstructor>(), (services) => SocketServer.SocketServer.of({ address: NetAddress.inetAddressUnsafe(NetAddress.ipv4Unspecified, 0), run: (handler) => Effect.provide(run(handler), services) }));
        return RpcServer.layer(group, { disableFatalDefects, ...serverOptions }).pipe(Layer.provide(RpcServer.layerProtocolSocketServer), Layer.provide(Layer.effect(SocketServer.SocketServer)(server)));
    },
    listen,
    serves,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Peer };
