import { Array, Cause, Context, Deferred, Duration, Effect, Exit, flow, Function, Latch, Layer, MutableRef, Number, Option, Predicate, Record, Ref, Result, Schedule, Schema, Scope, Stream, TxRef, TxSubscriptionRef } from 'effect';
import { Headers, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerRespondable, HttpServerResponse, Url, UrlParams } from 'effect/http';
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
type DialOptions<E = never, R = never> = NonNullable<Parameters<typeof Socket.makeWebSocket>[1]> &
    NonNullable<Parameters<typeof RpcServer.layer>[1]> & {
        readonly url: URL;
        readonly peer?: Effect.Effect<UrlParams.Input, E, R> | undefined;
        readonly redial?: Duration.Input | Schedule.Schedule<unknown, Socket.SocketError> | undefined;
    };
type ListenBase<Rpcs extends Rpc.Any, Identity, Flatten extends boolean, EAuth = never, RAuth = never, EConnect = never, EDisconnect = never> = Omit<NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>, 'retryPolicy' | 'retryTransientErrors' | 'onTransientError'> &
    Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & {
        readonly flatten?: Flatten | undefined;
        readonly path: HttpRouter.PathInput;
        readonly origin?: string | Predicate.Predicate<Option.Option<string>> | undefined;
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
    readonly waitFor: {
        (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>): Effect.Effect<Peer<Rpcs, Identity, Flatten>>;
        (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError>;
    };
}
type RouteRequirements<Rpcs extends Rpc.Any, RD = never, EI = never, RAuth = never> = HttpRouter.HttpRouter | RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RD | RAuth | HttpRouter.Request.From<'Error', HttpServerError.HttpServerError | EI>;
type PeerState<Rpcs extends Rpc.Any, Identity, Flatten extends boolean> = { readonly _tag: 'Pending' } | { readonly _tag: 'Connected'; readonly peer: Peer<Rpcs, Identity, Flatten> } | { readonly _tag: 'Disconnected' };
type RedialStep = Effect.Success<ReturnType<typeof Schedule.toStep<unknown, Socket.SocketError, never, never>>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUPERSEDED = new Socket.CloseEvent(4000, 'superseded by newer peer of its key');
const GOING_AWAY = new Socket.CloseEvent(1001, 'server shutting down');
const CLOSED = new Socket.CloseEvent(1000);
const REQUESTS = 'requests';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOpenError = (error: unknown): error is Socket.SocketError => Socket.isSocketError(error) && Schema.is(Socket.SocketOpenError)(error.reason);
const ensureOpenError = (error: Socket.SocketError) => (Schema.is(Socket.SocketOpenError)(error.reason) ? error : Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause: error }) }));

const servesGroup =
    <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) =>
    ({ requests }: { readonly requests: ReadonlySet<string> }) =>
        requests.isSupersetOf(group.requests);

const runPeerHook = <T, EHook>(name: string, hook: (value: T) => Effect.Effect<void, EHook>, value: T): Effect.Effect<void> => Effect.suspend(() => hook(value)).pipe(Effect.catchCauseIf(Cause.hasInterruptsOnly, Function.constant(Effect.void)), Effect.ignoreCause({ log: 'Unhandled', message: `Peer ${name} failed` }));

const runRedialStep = (current: MutableRef.MutableRef<Option.Option<RedialStep>>, schedule: Schedule.Schedule<unknown, Socket.SocketError>, now: number, open: Socket.SocketError) =>
    current.pipe(
        MutableRef.get,
        Option.match({
            onSome: Effect.succeed,
            onNone: () => Schedule.toStep(schedule).pipe(Effect.tap((next) => Effect.sync(() => MutableRef.set(current, Option.some(next))))),
        }),
        Effect.flatMap((step) => step(now, open)),
    );

const buildScheduleRedial = <X>(schedule: Schedule.Schedule<unknown, Socket.SocketError>) => ({
    label: 'per schedule after a refusal',
    schedule: Schedule.fromStep(
        Effect.sync(() => {
            const current = MutableRef.make<Option.Option<RedialStep>>(Option.none());
            return (now: number, input: Exit.Exit<boolean, X | Socket.SocketError>): Effect.Effect<[unknown, Duration.Duration], Cause.Done<unknown>> =>
                input.pipe(
                    Exit.findErrorOption,
                    Option.filter(isOpenError),
                    Option.match({
                        onNone: () => {
                            MutableRef.set(current, Option.none());
                            return Effect.succeed<[unknown, Duration.Duration]>([undefined, Duration.zero]);
                        },
                        onSome: (open) => runRedialStep(current, schedule, now, open),
                    }),
                );
        }),
    ),
});

const buildFixedRedial = <X>(delayInput: Duration.Input) => {
    const delay = Duration.fromInputUnsafe(delayInput);
    return {
        label: `in ${Duration.format(delay)} after a refusal`,
        schedule: Schedule.forever.pipe(
            Schedule.setInputType<Exit.Exit<boolean, X | Socket.SocketError>>(),
            Schedule.addDelay(({ input }) => Effect.succeed(input.pipe(Exit.findErrorOption, Option.exists(isOpenError)) ? delay : Duration.zero)),
        ),
    };
};

const buildRedialSchedule = <X>(redial: Duration.Input | Schedule.Schedule<unknown, Socket.SocketError>) => (Schedule.isSchedule(redial) ? buildScheduleRedial<X>(redial) : buildFixedRedial<X>(redial));

const connect = Effect.fnUntraced(
    function* <A, X, Y>(href: string, options: NonNullable<Parameters<typeof Socket.makeWebSocket>[1]>, handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
        const { reader, writer } = yield* Socket.makeWebSocket(href, options);
        const [opened, superseded] = yield* Effect.all([Effect.mapError(reader, ensureOpenError), Ref.make(false)]);
        const pull = Effect.tapError(opened.pull, ({ reason }) => Ref.set(superseded, Schema.is(Socket.SocketCloseError)(reason) && reason.code === SUPERSEDED.code));
        yield* handler(Socket.make({ reader: Effect.succeed({ ...opened, pull }), writer }));
        return yield* Ref.get(superseded);
    },
    Effect.scoped,
    Effect.exit,
);

const dial = <Rpcs extends Rpc.Any, E = never, R = never>(group: RpcGroup.RpcGroup<Rpcs>, { url, peer, redial = Duration.seconds(1), openTimeout, protocols, headers, highWaterMark, disableFatalDefects = true, ...serverOptions }: DialOptions<E, R>) => {
    const socketOptions = { openTimeout, protocols, headers, highWaterMark };
    const advertised = globalThis.Array.from(group.requests.keys(), (tag): readonly [string, string] => [REQUESTS, tag]);
    const target =
        peer === undefined
            ? Effect.succeed(Url.modifyUrlParams(url, (existing) => existing.pipe(UrlParams.remove(REQUESTS), UrlParams.appendAll(advertised))).href)
            : Effect.map(peer, (identity) => Url.modifyUrlParams(url, (existing) => existing.pipe(UrlParams.setAll(identity), UrlParams.remove(REQUESTS), UrlParams.appendAll(advertised))).href);
    const run = Effect.fnUntraced(
        function* <A, X, Y>(handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
            const superseded = yield* Ref.make(false);
            const { label, schedule } = buildRedialSchedule<X>(redial);
            const isSuperseded = (exit: Exit.Exit<boolean, X | Socket.SocketError>) => Exit.isSuccess(exit) && exit.value;
            yield* Stream.fromEffectSchedule(
                Effect.flatMap(target, (href) => connect(href, socketOptions, handler)),
                schedule,
            ).pipe(
                Stream.tap((exit) => Ref.set(superseded, isSuperseded(exit))),
                Stream.takeUntil(isSuperseded),
                Stream.map(flow(Exit.getCause, Option.filter(Predicate.not(Cause.hasInterruptsOnly)), Option.map(Cause.pretty))),
                Stream.changes,
                Stream.filterMap(Result.fromOption(Function.constVoid)),
                Stream.runForEach((failure) => Effect.logError(`${url.href}: peer failed, redial at once after a close, ${label}`, failure)),
            );
            const replaced = yield* Ref.get(superseded);
            yield* Effect.logInfo(replaced ? `${url.href}: peer ended, newer peer of its key connected` : `${url.href}: peer ended, redial schedule exhausted`);
        },
        Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons<never>(cause.reasons.filter(Cause.isInterruptReason))) : Effect.logError(`${url.href}: peer ended, peer identity failed`, cause))),
        Effect.andThen(Effect.never),
    );
    const server = Effect.map(Effect.context<R | Socket.WebSocketConstructor>(), (services) =>
        SocketServer.SocketServer.of({
            address: NetAddress.inetAddressUnsafe(NetAddress.ipv4Unspecified, 0),
            run: (handler) => Effect.provide(run(handler), services),
        }),
    );
    return RpcServer.layer(group, { disableFatalDefects, ...serverOptions }).pipe(Layer.provide(RpcServer.layerProtocolSocketServer), Layer.provide(Layer.effect(SocketServer.SocketServer)(server)));
};

const claimConnection = <Rpcs extends Rpc.Any, Identity, Flatten extends boolean>(state: TxRef.TxRef<PeerState<Rpcs, Identity, Flatten>>, links: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>, name: string, entry: Peer<Rpcs, Identity, Flatten>) =>
    Effect.tx(
        Effect.gen(function* () {
            const current = yield* TxRef.get(state);
            const claim = Effect.gen(function* () {
                yield* TxRef.set(state, { _tag: 'Connected', peer: entry });
                const held = yield* TxSubscriptionRef.get(links);
                yield* TxSubscriptionRef.set(links, Record.set(held, name, entry));
                return Option.some({ stale: Record.get(held, name) });
            });
            return current._tag === 'Pending' ? yield* claim : Option.none();
        }),
    );

const releaseConnection = <Rpcs extends Rpc.Any, Identity, Flatten extends boolean>(state: TxRef.TxRef<PeerState<Rpcs, Identity, Flatten>>, links: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>, name: string) =>
    Effect.tx(
        Effect.gen(function* () {
            const previous = yield* TxRef.get(state);
            yield* TxRef.set(state, { _tag: 'Disconnected' });
            const removeIfOwned =
                previous._tag === 'Connected'
                    ? TxSubscriptionRef.get(links).pipe(
                          Effect.map(Option.liftPredicate((held) => Option.contains(Record.get(held, name), previous.peer))),
                          Effect.flatMap(
                              flow(
                                  Option.map((held) => TxSubscriptionRef.set(links, Record.remove(held, name))),
                                  Effect.transposeOption,
                              ),
                          ),
                          Effect.as(Option.some(previous.peer)),
                      )
                    : Effect.succeedNone;
            return yield* removeIfOwned;
        }),
    );

const upgradePeer = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, EAuth, RAuth, EConnect, EDisconnect, const Flatten extends boolean>(
    request: HttpServerRequest.HttpServerRequest,
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
    links: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>,
    identify: Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
) {
    const [{ key: name, identity }, params, scope] = yield* Effect.all([identify, HttpServerRequest.ParsedSearchParams, Effect.scope]);
    const [socket, made, state, ended] = yield* Effect.all([request.upgrade, Deferred.make<Peer<Rpcs, Identity, Flatten>>(), TxRef.make<PeerState<Rpcs, Identity, Flatten>>({ _tag: 'Pending' }), Latch.make()]);
    const { onConnect, onDisconnect } = options;
    const hookScope = onConnect === undefined ? Option.none() : Option.some(yield* Scope.fork(scope));
    const writer = yield* socket.writer;
    const requests: ReadonlySet<string> = new Set(Array.ensure(params[REQUESTS] ?? []));
    const finishConnect = Effect.fnUntraced(function* (entry: Peer<Rpcs, Identity, Flatten>, stale: Option.Option<Peer<Rpcs, Identity, Flatten>>) {
        yield* Effect.logInfo('peer connected');
        yield* Option.all({ hook: Option.fromUndefinedOr(onConnect), ownedScope: hookScope }).pipe(
            Option.map(({ hook, ownedScope }) => runPeerHook('onConnect', hook, entry).pipe(Effect.interruptible, Effect.forkIn(ownedScope, { startImmediately: true }))),
            Effect.transposeOption,
        );
        yield* stale.pipe(
            Option.map((previous) => previous.disconnect(SUPERSEDED)),
            Effect.transposeOption,
        );
    });
    const finishDisconnect = Effect.fnUntraced(function* (removed: Peer<Rpcs, Identity, Flatten>) {
        yield* hookScope.pipe(
            Option.map((ownedScope) => Scope.close(ownedScope, Exit.void)),
            Effect.transposeOption,
        );
        yield* Effect.logInfo('peer disconnected');
        yield* Option.fromUndefinedOr(onDisconnect).pipe(
            Option.map((hook) => runPeerHook('onDisconnect', hook, removed)),
            Effect.transposeOption,
        );
        yield* ended.open;
    });
    const hooks = {
        onConnect: Deferred.await(made).pipe(Effect.flatMap((entry) => claimConnection(state, links, name, entry).pipe(Effect.flatMap(Option.match({ onNone: Function.constant(Effect.void), onSome: ({ stale }) => finishConnect(entry, stale) }))))),
        onDisconnect: releaseConnection(state, links, name).pipe(Effect.flatMap(Option.match({ onNone: () => ended.open, onSome: finishDisconnect }))),
    };
    const { pingInterval = Duration.infinity, pingTimeout, onPingTimeout, flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing } = options;
    const protocol = yield* RpcClient.makeProtocolSocket({ pingInterval, pingTimeout, onPingTimeout, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(RpcClient.ConnectionHooks, hooks), Effect.provideService(Socket.Socket, socket), Effect.annotateLogs(params));
    const client = yield* Effect.provideService(RpcClient.make(group, { flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing }), RpcClient.Protocol, protocol);
    const disconnect = (close: Socket.CloseEvent = CLOSED) => Effect.ignore(writer.write(close));
    const serves = <Sub extends Rpc.Any>(sub: RpcGroup.RpcGroup<Sub>) => requests.isSupersetOf(sub.requests);
    yield* Deferred.succeed(made, { key: name, identity, requests, client, serves, disconnect });
    return yield* Effect.as(ended.await, HttpServerResponse.empty());
});

const accept = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, EAuth, RAuth, EConnect, EDisconnect, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth, EConnect, EDisconnect>,
    links: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>,
    identify: Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
    isOriginAllowed: (headers: Headers.Headers) => boolean,
) {
    const request = yield* HttpServerRequest.HttpServerRequest;
    const proceed = () => upgradePeer(request, group, options, links, identify);
    const { authorize } = options;
    const authorized = authorize === undefined ? proceed() : authorize(request).pipe(Effect.result, Effect.flatMap(Result.match({ onFailure: (failure) => HttpServerRespondable.toResponseOrElse(failure, HttpServerResponse.empty({ status: 403 })), onSuccess: proceed })));
    return yield* isOriginAllowed(request.headers) ? authorized : Effect.succeed(HttpServerResponse.empty({ status: 403 }));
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
    const { origin } = options;
    const matchOrigin = Predicate.isString(origin) ? Option.contains(origin) : origin;
    const isOriginAllowed = matchOrigin === undefined ? Function.constTrue : (headers: Headers.Headers) => matchOrigin(Headers.get(headers, 'origin'));
    const nextId = counter.pipe(Ref.updateAndGet(Number.increment), Effect.map(String));
    const resolved = identify(nextId);
    yield* router.add(
        'GET',
        options.path,
        Effect.updateContext(accept(group, options, links, resolved, isOriginAllowed), (context: Context.Context<HttpRouter.Provided>) => Context.merge(services, context)),
    );
    const findMatch = (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>) => TxSubscriptionRef.get(links).pipe(Effect.map(Record.values), Effect.map(Array.findFirst(match)));
    const awaitMatch = (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>): Effect.Effect<Peer<Rpcs, Identity, Flatten>> => findMatch(match).pipe(Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: Function.constant(Effect.txRetry) })), Effect.tx);
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>): Effect.Effect<Peer<Rpcs, Identity, Flatten>>;
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError>;
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout?: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError> {
        const duration = Duration.fromInputUnsafe(timeout ?? Duration.infinity);
        return Duration.isLessThanOrEqualTo(duration, Duration.zero)
            ? Effect.flatMap(
                  findMatch(match),
                  Effect.fromOption(() => RpcError.of({ _tag: 'DeadlineExceeded', duration: Duration.zero }, options.path)),
              )
            : Effect.timeoutOrElse(awaitMatch(match), { duration, orElse: () => RpcError.of({ _tag: 'DeadlineExceeded', duration }, options.path) });
    }
    return {
        peers: links.pipe(TxSubscriptionRef.get, Effect.map(Record.values)),
        changes: links.pipe(TxSubscriptionRef.changesStream, Stream.map(Record.values)),
        get: (key: string) => links.pipe(TxSubscriptionRef.get, Effect.map(Record.get(key))),
        waitFor,
    };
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
    dial,
    listen,
    serves: servesGroup,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Peer };
