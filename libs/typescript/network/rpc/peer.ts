import { Array, Cause, Context, Deferred, Duration, Effect, Exit, Function, Latch, Layer, Number, Option, Predicate, Record, Ref, Result, Schedule, Schema, Scope, Semaphore, Stream, SubscriptionRef } from 'effect';
import { Headers, HttpRouter, type HttpServerError, HttpServerRequest, HttpServerRespondable, HttpServerResponse, Url, UrlParams } from 'effect/http';
import { NetAddress } from 'effect/net';
import { type Rpc, RpcClient, type RpcClientError, type RpcGroup, type RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { RpcError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface Peer<Rpcs extends Rpc.Any, Identity = undefined, Flatten extends boolean = false> {
    readonly key: string;
    readonly identity: Identity;
    readonly requests: ReadonlySet<string>;
    readonly client: Flatten extends true ? RpcClient.RpcClient.Flat<Rpcs, RpcClientError.RpcClientError> : RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>;
    readonly serves: <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) => boolean;
    readonly disconnect: (close?: Socket.CloseEvent) => Effect.Effect<void>;
}
type SocketOptions = NonNullable<Parameters<typeof Socket.makeWebSocket>[1]>;
type ServerOptions = NonNullable<Parameters<typeof RpcServer.layer>[1]>;
type DialOptions<E = never, R = never> = SocketOptions &
    ServerOptions & {
        readonly url: URL;
        readonly peer?: Effect.Effect<UrlParams.Input, E, R> | undefined;
        readonly redial?: Duration.Input | Schedule.Schedule<unknown, Socket.SocketError> | undefined;
    };
type ProtocolOptions = Omit<NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>, 'retryPolicy' | 'retryTransientErrors' | 'onTransientError'>;
type ClientOptions<Flatten extends boolean> = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & {
    readonly flatten?: Flatten | undefined;
};
type Authorize<EAuth = never, RAuth = never> = (request: HttpServerRequest.HttpServerRequest) => Effect.Effect<void, EAuth, RAuth | HttpRouter.Provided>;
type PeerHook<Rpcs extends Rpc.Any, Identity, Flatten extends boolean> = (peer: Peer<Rpcs, Identity, Flatten>) => Effect.Effect<void>;
type ListenBase<Rpcs extends Rpc.Any, Identity, Flatten extends boolean, EAuth = never, RAuth = never> = ProtocolOptions &
    ClientOptions<Flatten> & {
        readonly path: HttpRouter.PathInput;
        readonly origin?: string | Predicate.Predicate<Option.Option<string>> | undefined;
        readonly authorize?: Authorize<EAuth, RAuth> | undefined;
        readonly onConnect?: PeerHook<NoInfer<Rpcs>, NoInfer<Identity>, NoInfer<Flatten>> | undefined;
        readonly onDisconnect?: PeerHook<NoInfer<Rpcs>, NoInfer<Identity>, NoInfer<Flatten>> | undefined;
    };
interface ListenIdentified<Rpcs extends Rpc.Any, Identity, RD, Flatten extends boolean, EAuth = never, RAuth = never> extends ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth> {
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

const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const isOpenError = (error: unknown): error is Socket.SocketError => Socket.isSocketError(error) && Schema.is(Socket.SocketOpenError)(error.reason);
const ensureOpenError = (error: Socket.SocketError) => (Schema.is(Socket.SocketOpenError)(error.reason) ? error : openError(error));

const originAllowed = (origin: ListenBase<Rpc.Any, unknown, boolean>['origin'], headers: Headers.Headers) => {
    if (origin === undefined) {
        return true;
    }
    const header = Headers.get(headers, 'origin');
    return Predicate.isString(origin) ? Option.contains(header, origin) : origin(header);
};

const runPeerHook = <Rpcs extends Rpc.Any, Identity, Flatten extends boolean>(name: string, hook: PeerHook<Rpcs, Identity, Flatten> | undefined, peer: Peer<Rpcs, Identity, Flatten>): Effect.Effect<void> =>
    hook === undefined
        ? Effect.void
        : Effect.catchCauseIf(
              Effect.suspend(() => hook(peer)),
              Predicate.not(Cause.hasInterruptsOnly),
              (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: `Peer ${name} failed` }),
          );

const buildRedialSchedule = <X>(redial: Duration.Input | Schedule.Schedule<unknown, Socket.SocketError>) => {
    if (!Schedule.isSchedule(redial)) {
        const delay = Duration.fromInputUnsafe(redial);
        return {
            label: `in ${Duration.format(delay)} after a refusal`,
            schedule: Schedule.forever.pipe(
                Schedule.setInputType<Exit.Exit<boolean, X | Socket.SocketError>>(),
                Schedule.addDelay(({ input }) => Effect.succeed(Option.exists(Exit.findErrorOption(input), isOpenError) ? delay : Duration.zero)),
            ),
        };
    }
    const makeStep = Effect.sync(() => {
        let current: Option.Option<RedialStep> = Option.none();
        const acquireAndStep = (now: number, error: Socket.SocketError) =>
            Effect.flatMap(Schedule.toStep(redial), (step) => {
                current = Option.some(step);
                return step(now, error);
            });
        return (now: number, input: Exit.Exit<boolean, X | Socket.SocketError>) => {
            const open = Option.filter(Exit.findErrorOption(input), isOpenError);
            if (Option.isNone(open)) {
                current = Option.none();
                return Effect.succeed<[unknown, Duration.Duration]>([undefined, Duration.zero]);
            }
            return Option.isSome(current) ? current.value(now, open.value) : acquireAndStep(now, open.value);
        };
    });
    return {
        label: 'per schedule after a refusal',
        schedule: Schedule.fromStep(makeStep),
    };
};

const connect = Effect.fnUntraced(
    function* <A, X, Y>(href: string, options: SocketOptions, handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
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
    const socketOptions: SocketOptions = { openTimeout, protocols, headers, highWaterMark };
    const advertised = [...group.requests.keys()].map((tag): readonly [string, string] => [REQUESTS, tag]);
    const target =
        peer === undefined
            ? Effect.succeed(Url.modifyUrlParams(url, (existing) => existing.pipe(UrlParams.remove(REQUESTS), UrlParams.appendAll(advertised))).href)
            : Effect.map(peer, (identity) => Url.modifyUrlParams(url, (existing) => existing.pipe(UrlParams.setAll(identity), UrlParams.remove(REQUESTS), UrlParams.appendAll(advertised))).href);
    const server = Effect.map(Effect.context<R | Socket.WebSocketConstructor>(), (services) => ({
        address: NetAddress.inetAddressUnsafe(NetAddress.ipv4Unspecified, 0),
        run: Effect.fnUntraced(
            function* <A, X, Y>(handler: (socket: Socket.Socket) => Effect.Effect<A, X, Y>) {
                const superseded = yield* Ref.make(false);
                const { label, schedule } = buildRedialSchedule<X>(redial);
                const isSuperseded = (exit: Exit.Exit<boolean, X | Socket.SocketError>) => Exit.isSuccess(exit) && exit.value;
                yield* Stream.fromEffectSchedule(
                    Effect.flatMap(target, (href) => connect(href, socketOptions, handler)),
                    schedule,
                ).pipe(
                    Stream.tap((exit) => (isSuperseded(exit) ? Ref.set(superseded, true) : Effect.void)),
                    Stream.takeUntil(isSuperseded),
                    Stream.map((exit) => Option.map(Option.filter(Exit.getCause(exit), Predicate.not(Cause.hasInterruptsOnly)), Cause.pretty)),
                    Stream.changes,
                    Stream.runForEach(Option.match({ onNone: () => Effect.void, onSome: (failure) => Effect.logError(`${url.href}: peer failed, redial at once after a close, ${label}`, failure) })),
                );
                const replaced = yield* Ref.get(superseded);
                yield* Effect.logInfo(replaced ? `${url.href}: peer ended, newer peer of its key connected` : `${url.href}: peer ended, redial schedule exhausted`);
            },
            Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.interrupt : Effect.logError(`${url.href}: peer ended, peer identity failed`, cause))),
            Effect.andThen(Effect.never),
            Effect.provide(services),
        ),
    }));
    return RpcServer.layer(group, { disableFatalDefects, ...serverOptions }).pipe(Layer.provide(RpcServer.layerProtocolSocketServer), Layer.provide(Layer.effect(SocketServer.SocketServer)(server)));
};

const accept = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, EAuth, RAuth, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth>,
    links: SubscriptionRef.SubscriptionRef<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>,
    identify: Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
    request: HttpServerRequest.HttpServerRequest,
) {
    if (options.authorize !== undefined) {
        const authResult = yield* Effect.result(options.authorize(request));
        if (Result.isFailure(authResult)) {
            return yield* HttpServerRespondable.toResponseOrElse(authResult.failure, HttpServerResponse.empty({ status: 403 }));
        }
    }
    const [{ key: name, identity }, params, scope] = yield* Effect.all([identify, HttpServerRequest.ParsedSearchParams, Effect.scope]);
    const [socket, made, state, ended, hookScope] = yield* Effect.all([request.upgrade, Deferred.make<Peer<Rpcs, Identity, Flatten>>(), Ref.make<PeerState<Rpcs, Identity, Flatten>>({ _tag: 'Pending' }), Latch.make(), Scope.fork(scope)]);
    const transition = Semaphore.makeUnsafe(1);
    const writer = yield* socket.writer;
    const requests: ReadonlySet<string> = new Set(Option.match(Record.get(params, REQUESTS), { onNone: Array.empty, onSome: Array.ensure }));
    const replacePeer = (entry: Peer<Rpcs, Identity, Flatten>) => (held: Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>) => [Record.get(held, name), Record.set(held, name, entry)] as const;
    const removePeer = (peer: Peer<Rpcs, Identity, Flatten>) => (held: Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>) => (held[name] === peer ? Record.remove(held, name) : held);
    const enterConnected = Effect.fnUntraced(function* (entry: Peer<Rpcs, Identity, Flatten>) {
        const current = yield* Ref.get(state);
        if (current._tag !== 'Pending') {
            return Option.none<Option.Option<Peer<Rpcs, Identity, Flatten>>>();
        }
        yield* Ref.set(state, { _tag: 'Connected', peer: entry });
        const stale = yield* SubscriptionRef.modify(links, replacePeer(entry));
        yield* Effect.logInfo('peer connected');
        yield* runPeerHook('onConnect', options.onConnect, entry).pipe(Effect.interruptible, Effect.forkIn(hookScope, { startImmediately: true }));
        return Option.some(stale);
    }, Effect.uninterruptible);
    const leaveConnected = Effect.gen(function* () {
        const previous = yield* Ref.getAndSet(state, { _tag: 'Disconnected' });
        if (previous._tag !== 'Connected') {
            return Option.none<Peer<Rpcs, Identity, Flatten>>();
        }
        yield* SubscriptionRef.update(links, removePeer(previous.peer));
        return Option.some(previous.peer);
    });
    const hooks = {
        onConnect: Effect.gen(function* () {
            const entry = yield* Deferred.await(made);
            const joined = yield* transition.withPermits(1)(enterConnected(entry));
            if (Option.isSome(joined)) {
                yield* Effect.transposeOption(Option.map(joined.value, (previous) => previous.disconnect(SUPERSEDED)));
            }
        }),
        onDisconnect: Effect.gen(function* () {
            const removed = yield* transition.withPermits(1)(leaveConnected);
            if (Option.isSome(removed)) {
                yield* Scope.close(hookScope, Exit.void);
                yield* Effect.logInfo('peer disconnected');
                yield* runPeerHook('onDisconnect', options.onDisconnect, removed.value);
            }
            yield* ended.open;
        }),
    };
    const { pingInterval = Duration.infinity, pingTimeout, onPingTimeout, flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing } = options;
    const protocol = yield* RpcClient.makeProtocolSocket({ pingInterval, pingTimeout, onPingTimeout, retryPolicy: Schedule.recurs(0) }).pipe(Effect.provideService(RpcClient.ConnectionHooks, hooks), Effect.provideService(Socket.Socket, socket), Effect.annotateLogs(params));
    const client = yield* Effect.provideService(RpcClient.make(group, { flatten, spanPrefix, spanAttributes, generateRequestId, disableTracing }), RpcClient.Protocol, protocol);
    const disconnect = (close: Socket.CloseEvent = CLOSED) => Effect.ignore(writer.write(close));
    const serves = <Sub extends Rpc.Any>(sub: RpcGroup.RpcGroup<Sub>) => requests.isSupersetOf(sub.requests);
    yield* Deferred.succeed(made, { key: name, identity, requests, client, serves, disconnect });
    return yield* Effect.as(ended.await, HttpServerResponse.empty());
});

const register = Effect.fnUntraced(function* <Rpcs extends Rpc.Any, Identity, EI, RD, EAuth, RAuth, const Flatten extends boolean>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenBase<Rpcs, Identity, Flatten, EAuth, RAuth>,
    identify: (nextId: Effect.Effect<string>) => Effect.Effect<{ readonly key: string; readonly identity: Identity }, EI, HttpServerRequest.ParsedSearchParams | RD>,
) {
    const [router, links, counter, services, maybeScope] = yield* Effect.all([
        HttpRouter.HttpRouter,
        SubscriptionRef.make<Record.ReadonlyRecord<string, Peer<Rpcs, Identity, Flatten>>>({}),
        Ref.make(0),
        Effect.context<RpcSerialization.RpcSerialization | Rpc.MiddlewareClient<Rpcs> | RD | RAuth>(),
        Effect.serviceOption(Scope.Scope),
    ]);
    if (Option.isSome(maybeScope)) {
        yield* Scope.addFinalizer(maybeScope.value, SubscriptionRef.get(links).pipe(Effect.flatMap((held) => Effect.forEach(Record.values(held), (entry) => entry.disconnect(GOING_AWAY), { discard: true, concurrency: 'unbounded' }))));
    }
    const nextId = Effect.map(Ref.updateAndGet(counter, Number.increment), String);
    const resolved = identify(nextId);
    yield* router.add('GET', options.path, (request) =>
        originAllowed(options.origin, request.headers) ? Effect.updateContext(accept(group, options, links, resolved, request), (context: Context.Context<HttpRouter.Provided>) => Context.merge(services, context)) : Effect.succeed(HttpServerResponse.empty({ status: 403 })),
    );
    const changes = Stream.map(SubscriptionRef.changes(links), Record.values);
    const findPeer = (match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>) =>
        changes.pipe(
            Stream.filterMap((entries) => Result.fromOption(Array.findFirst(entries, match), Function.constVoid)),
            Stream.runHead,
            Effect.flatMap(Effect.fromOption),
            Effect.orDie,
        );
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>): Effect.Effect<Peer<Rpcs, Identity, Flatten>>;
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError>;
    function waitFor(match: Predicate.Predicate<Peer<Rpcs, Identity, Flatten>>, timeout?: Duration.Input): Effect.Effect<Peer<Rpcs, Identity, Flatten>, RpcError> {
        const immediate = Effect.map(SubscriptionRef.get(links), (held) => Array.findFirst(Record.values(held), match));
        if (timeout === undefined) {
            return Effect.flatMap(immediate, Option.match({ onSome: Effect.succeed, onNone: () => findPeer(match) }));
        }
        const duration = Duration.fromInputUnsafe(timeout);
        if (!Duration.isFinite(duration)) {
            return Effect.flatMap(immediate, Option.match({ onSome: Effect.succeed, onNone: () => findPeer(match) }));
        }
        const expired = RpcError.of({ _tag: 'DeadlineExceeded', duration }, options.path);
        const awaited = Duration.isLessThanOrEqualTo(duration, Duration.zero) ? expired() : Effect.timeoutOrElse(findPeer(match), { duration, orElse: expired });
        return Effect.flatMap(immediate, Option.match({ onSome: Effect.succeed, onNone: Function.constant(awaited) }));
    }
    return {
        peers: Effect.map(SubscriptionRef.get(links), Record.values),
        changes,
        get: (key: string) => Effect.map(SubscriptionRef.get(links), Record.get(key)),
        waitFor,
    };
});

function listen<Rpcs extends Rpc.Any, Identity, RD, EAuth = never, RAuth = never, const Flatten extends boolean = false>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenIdentified<Rpcs, Identity, RD, Flatten, EAuth, RAuth>,
): Effect.Effect<Listener<Rpcs, Identity, Flatten>, never, RouteRequirements<Rpcs, RD, Schema.SchemaError, RAuth>>;
function listen<Rpcs extends Rpc.Any, EAuth = never, RAuth = never, const Flatten extends boolean = false>(group: RpcGroup.RpcGroup<Rpcs>, options: ListenBase<Rpcs, undefined, Flatten, EAuth, RAuth>): Effect.Effect<Listener<Rpcs, undefined, Flatten>, never, RouteRequirements<Rpcs, never, never, RAuth>>;
function listen<Rpcs extends Rpc.Any, Identity, RD, EAuth = never, RAuth = never, const Flatten extends boolean = false>(
    group: RpcGroup.RpcGroup<Rpcs>,
    options: ListenIdentified<Rpcs, Identity, RD, Flatten, EAuth, RAuth> | ListenBase<Rpcs, undefined, Flatten, EAuth, RAuth>,
): Effect.Effect<Listener<Rpcs, Identity, Flatten> | Listener<Rpcs, undefined, Flatten>, never, RouteRequirements<Rpcs, RD, Schema.SchemaError, RAuth>> {
    if ('peer' in options) {
        return register(group, options, () => HttpServerRequest.schemaSearchParams(options.peer).pipe(Effect.map((identity) => ({ key: options.key(identity), identity }))));
    }
    return register(group, options, (nextId) => Effect.map(nextId, (key) => ({ key, identity: undefined })));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Peer = {
    dial,
    listen,
    serves:
        <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) =>
        ({ requests }: { readonly requests: ReadonlySet<string> }) =>
            requests.isSupersetOf(group.requests),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Peer };
