import { inheritProcess } from '@rasm/process/inherit';
import { ChildProcessTransport } from '@rasm/rpc/transport/child-process';
import { Array, Cause, Channel, Chunk, Context, Deferred, Effect, Fiber, Function, HashMap, Layer, LogLevel, Match, MutableRef, Number, Option, Predicate, PubSub, RcMap, Record, Result, Schema, Semaphore, Sink, Stream, Struct, SubscriptionRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess } from 'effect/process';
import { RpcClient, type RpcClientError, RpcSerialization, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import type { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import type { InstanceEvent } from '#/application/instance-event';
import { Instances } from '#/application/instances';
import { AutomationError } from '#/errors';
import { AutomationRpcs } from '#/rpcs';

// --- [VALUES] --------------------------------------------------------------------------

const severities = new Map(LogLevel.values.filter((level) => level !== 'All' && level !== 'None').map((level) => [level.toUpperCase(), level] as const));

// --- [TYPES] ---------------------------------------------------------------------------

type Launched = typeof AutomationRpcs.LaunchEvent.cases.launched.Type;
type Read<A> = Result.Result<A, typeof AutomationError.Thrown.Type>;
type Inventory<A> = Option.Option<{ readonly latest: Read<A>; readonly retained: Read<A> }>;

type Watch = { readonly connection: number; readonly watch: string } & ({ readonly referenceScope: string; readonly mode: typeof Instance.ObservationMode.Type } | { readonly pending: Chunk.Chunk<Pick<Received, 'referenceScope' | 'event'>> });

type Received = { readonly connection: number; readonly watch: Option.Option<string>; readonly referenceScope: string; readonly event: InstanceEvent };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEvent = Schema.decodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const decodeDiagnostic = Schema.decodeOption(Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ severity_text: Schema.String, body: Schema.String }), [Schema.Record(Schema.String, Schema.Json)])));
const logDiagnostic = (line: string) => Option.match(decodeDiagnostic(line), { onNone: () => (line.length === 0 ? Effect.void : Effect.logWarning(line)), onSome: ({ body, ...fields }) => Effect.logWithLevel(severities.get(fields.severity_text) ?? 'Warn')(body).pipe(Effect.annotateLogs(fields)) });
const diagnostics = Channel.decodeText<never, void>().pipe(Channel.pipeTo(Channel.splitLines<never, void>()), Channel.pipeTo(Sink.toChannel(Sink.forEach(logDiagnostic))), Sink.fromChannel);
const reconnecting = Schema.is(Schema.Union([Socket.SocketCloseError, Socket.SocketReadError]));
const isWatched = Schema.is(Instance.Watched);

const publish = <A>(inventory: SubscriptionRef.SubscriptionRef<Inventory<A>>, latest: Read<A>) =>
    SubscriptionRef.update(inventory, (prior): Inventory<A> => {
        const retained = Option.filter(Option.map(prior, Struct.get('retained')), (read) => Result.isFailure(latest) && Result.isSuccess(read));
        return Option.some({ latest, retained: Option.getOrElse(retained, () => latest) });
    });

const connectClient = Effect.fnUntraced(function* <R>(name: string, connect: (onConnect: Effect.Effect<void>, onOpenError: (error: RpcClientError.RpcClientError) => Effect.Effect<void>) => Effect.Effect<RpcClient.FromGroup<typeof AutomationRpcs, RpcClientError.RpcClientError>, never, R>) {
    const [connectionCount, openFailure, installed, instances, session, events, observations, turns, subscription] = yield* Effect.all([
        SubscriptionRef.make(0),
        Deferred.make<never, RpcClientError.RpcClientError>(),
        SubscriptionRef.make<Inventory<typeof Installation.Listing.Type>>(Option.none()),
        SubscriptionRef.make<Inventory<Instances>>(Option.none()),
        SubscriptionRef.make(Option.none<typeof AutomationRpcs.LoginSession.Type>()),
        PubSub.unbounded<Received>(),
        PubSub.unbounded<typeof AutomationRpcs.Event.cases.observed.Type>(),
        RcMap.make({ lookup: Function.constant(Semaphore.make(1)) }),
        Semaphore.make(1),
    ]);
    const watches = MutableRef.make(HashMap.empty<Instance['instance'], Watch>());
    const disconnected = AutomationError.of({ _tag: 'ended' }, name);
    const reset = Effect.all([SubscriptionRef.set(installed, Option.none()), SubscriptionRef.set(instances, Option.none()), SubscriptionRef.set(session, Option.none()), Effect.sync(() => MutableRef.set(watches, HashMap.empty()))], { discard: true });
    const client = yield* connect(subscription.withPermit(Effect.andThen(reset, SubscriptionRef.update(connectionCount, Number.increment))), (error) => Effect.asVoid(Deferred.fail(openFailure, error)));
    const connections = SubscriptionRef.changes(connectionCount).pipe(Stream.filter(Number.isGreaterThan(0)));
    const openingFailed = Deferred.await(openFailure);
    yield* connections.pipe(Stream.runHead, Effect.raceFirst(openingFailed));

    // --- [WATCHES]

    const connection = () => SubscriptionRef.getUnsafe(connectionCount);
    const watchOf = (instance: Instance['instance']) => Option.filter(HashMap.get(MutableRef.get(watches), instance), (entry) => entry.connection === connection());
    const watchId = (instance: Instance['instance']) => Option.flatMap(watchOf(instance), (entry) => ('referenceScope' in entry ? Option.some(Struct.pick(entry, ['connection', 'watch', 'referenceScope'])) : Option.none()));
    const latest = () => Option.flatMap(SubscriptionRef.getUnsafe(instances), (read) => Result.getSuccess(read.latest));
    const inTurn = <A, E>(instance: Instance['instance'], requested: number, request: () => Effect.Effect<A, E>) =>
        RcMap.get(turns, { instance, connection: requested }).pipe(
            Effect.flatMap((turn) => turn.withPermit(Effect.suspend((): Effect.Effect<A, E | AutomationError> => (requested === connection() ? request() : Effect.fail(disconnected))))),
            Effect.scoped,
        );
    const watch = ({ instance, mode }: Parameters<typeof client.watch>[0], requested = connection()) =>
        inTurn(instance, requested, () => {
            const held = Option.getOrElse(watchOf(instance), (): Watch => ({ connection: requested, watch: SecureRandom.uuidV4Unsafe(), pending: Chunk.empty() }));
            const reusable = Option.filter(
                Option.flatMap(latest(), (rows) => rows.get(instance)),
                (row): row is typeof Instance.Watched.Type => 'referenceScope' in held && held.mode === mode && isWatched(row) && Instance.isRunning(row) && held.referenceScope === row.referenceScope,
            );
            const current = () => Option.filter(watchOf(instance), (entry) => entry.watch === held.watch);
            const confirm = (watched: typeof Instance.Watched.Type) =>
                Effect.suspend(() =>
                    Option.match(
                        Option.filter(current(), () => watched.instance === instance),
                        {
                            onNone: () => Effect.fail(disconnected),
                            onSome: (active) => {
                                const { referenceScope } = watched;
                                const id = 'referenceScope' in active && active.referenceScope !== referenceScope ? SecureRandom.uuidV4Unsafe() : active.watch;
                                const association = { connection: requested, watch: id };
                                MutableRef.update(watches, (entries) => HashMap.set(entries, instance, { ...association, referenceScope, mode }));
                                const early = 'pending' in active ? active.pending : Chunk.empty<never>();
                                Chunk.forEach(early, (each) => each.referenceScope === referenceScope && PubSub.publishUnsafe(events, { connection: requested, watch: Option.some(id), ...each }));
                                return Effect.succeed({ ...association, watched });
                            },
                        },
                    ),
                );
            return Option.match(reusable, {
                onSome: (watched) => Effect.succeed({ connection: requested, watch: held.watch, watched }),
                onNone: () => {
                    MutableRef.update(watches, HashMap.set(instance, held));
                    return client.watch({ instance, mode }).pipe(
                        Effect.flatMap(confirm),
                        Effect.onError(() => Effect.sync(() => MutableRef.update(watches, (active) => (Option.exists(current(), (each) => 'pending' in each) ? HashMap.remove(active, instance) : active)))),
                    );
                },
            });
        });
    const release = ({ instance }: Parameters<typeof client.release>[0], requested = connection()) =>
        inTurn(instance, requested, () => {
            const held = watchOf(instance);
            MutableRef.update(watches, HashMap.remove(instance));
            return Option.isSome(held) ? client.release({ instance }) : Effect.void;
        });

    // --- [PUSHES]

    const handleChange = (received: Received) =>
        Effect.sync(() => {
            const { event, referenceScope } = received;
            const held = Option.getOrUndefined(watchOf(event.instance));
            const isExit = event.change._tag === 'exited';
            const matches = held !== undefined && Option.contains(received.watch, held.watch);
            const confirmed = matches && 'referenceScope' in held;
            const enqueue = (entry: Watch): Watch => (matches && 'pending' in entry ? { ...entry, pending: Chunk.append(entry.pending, { referenceScope, event }) } : entry);
            MutableRef.update(watches, (active) => (isExit ? HashMap.remove(active, event.instance) : HashMap.modify(active, event.instance, enqueue)));
            const visible = isExit || Option.isNone(received.watch) || (confirmed && held.referenceScope === referenceScope);
            return visible && PubSub.publishUnsafe(events, isExit && !confirmed ? { ...received, watch: Option.none() } : received);
        });
    const retireDeparted = (rows: Instances) =>
        Effect.sync(() => {
            const before = Option.flatMap(SubscriptionRef.getUnsafe(instances), ({ retained }) => Result.getSuccess(retained));
            MutableRef.update(
                watches,
                HashMap.filter((_, instance) => Option.match(rows.get(instance), { onSome: Instance.isRunning, onNone: () => !Option.exists(before, (prior) => prior.isRunning(instance)) })),
            );
        });
    const handleRead = <A>(subject: string, read: Result.Result<A, unknown>, onSuccess: (value: A) => Effect.Effect<unknown>) => Result.match(read, { onSuccess, onFailure: (failure) => Effect.logWarning(`${subject} read failed`, Cause.fail(failure)) });
    const handleEvent = (source: number, opening: HashMap.HashMap<Instance['instance'], Watch>) =>
        AutomationRpcs.Event.match({
            installations: ({ installations, unreadable }) => publish(installed, Result.succeed({ installations, unreadable })),
            instances: ({ read }) => {
                const rows = Result.map(read, (entries) => new Instances({ entries }));
                return Effect.andThen(handleRead('instances', rows, retireDeparted), publish(instances, rows));
            },
            changed: ({ referenceScope, read }) => handleRead('event', read, (event) => handleChange({ connection: source, watch: Option.map(HashMap.get(opening, event.instance), Struct.get('watch')), referenceScope, event })),
            observed: (observation) => PubSub.publish(observations, observation),
            session: ({ read }) => handleRead('session', read, (state) => SubscriptionRef.set(session, Option.some(state))),
        });
    const handlePush = (source: number) =>
        Effect.fnUntraced(function* (pushed: Schema.Json) {
            const opening = MutableRef.get(watches);
            const decoded = yield* Effect.result(decodeEvent(pushed));
            return yield* subscription.withPermit(
                Effect.suspend(() =>
                    source === connection()
                        ? Result.match(decoded, {
                              onSuccess: handleEvent(source, opening),
                              onFailure: (cause) => {
                                  const unread = Result.fail(AutomationError.of({ _tag: 'invalidReply' }, name, { cause }));
                                  return Effect.andThen(
                                      Effect.logError('server push decode failed', Cause.fail(cause)),
                                      Match.value(pushed).pipe(
                                          Match.when(Predicate.isTagged('instances'), () => publish(instances, unread)),
                                          Match.when(Predicate.isTagged('installations'), () => publish(installed, unread)),
                                          Match.orElse(() => Effect.void),
                                      ),
                                  );
                              },
                          })
                        : Effect.void,
                ),
            );
        });
    const eventFiber = yield* connections.pipe(
        Stream.switchMap((source) =>
            client.subscribe().pipe(
                Stream.tap(handlePush(source)),
                Stream.onEnd(Effect.fail(disconnected)),
                Stream.ensuring(subscription.withPermit(Effect.suspend(() => (source === connection() ? reset : Effect.void)))),
                Stream.catchIf(
                    (error) => error._tag === 'RpcClientError' && reconnecting(error.reason),
                    (error) => Stream.fromEffectDrain(Effect.logWarning('server connection ended, resubscribing', Cause.fail(error))),
                ),
            ),
        ),
        Stream.runDrain,
        Effect.raceFirst(openingFailed),
        Effect.mapError((cause) => (cause._tag === 'RpcClientError' ? AutomationError.of({ _tag: 'ended' }, name, { cause }) : cause)),
        Effect.forkScoped,
    );

    // --- [SERVICE]

    const ended = Effect.andThen(Fiber.join(eventFiber), Effect.fail(disconnected));
    const untilEnded = Stream.interruptWhen(Effect.ignore(ended));
    const inventory = <A>(ref: SubscriptionRef.SubscriptionRef<Inventory<A>>) => {
        const reads = SubscriptionRef.changes(ref).pipe(
            Stream.filterMap(Result.fromOption(Function.constVoid)),
            Stream.map(Struct.get('retained')),
            Stream.changesWith((left, right) => left === right),
        );
        const first = reads.pipe(Stream.runHead, Effect.flatMap(Effect.fromOption(() => disconnected)), Effect.flatMap(Effect.fromResult), Effect.raceFirst(ended));
        return { get: Effect.flatMap(SubscriptionRef.get(ref), Option.match({ onNone: () => first, onSome: ({ retained }) => Effect.fromResult(retained) })), changes: reads.pipe(Stream.filterMap(Function.identity), untilEnded) };
    };
    const running = inventory(instances);
    const follow = (instance: Instance['instance']) => running.changes.pipe(Stream.map((current) => current.get(instance)));
    return {
        ...client,
        watch,
        release,
        watchId,
        get connection() {
            return connection();
        },
        isLive: ({ connection: source, watch: id, referenceScope, event: { instance, change } }: Received) => source === connection() && (change._tag === 'exited' || Option.isNone(id) || Option.contains(watchId(instance), { connection: source, watch: id.value, referenceScope })),
        intern: ({ instance, locators }: Parameters<typeof client.intern>[0]) => (Array.isReadonlyArrayEmpty(locators) ? Effect.succeed([]) : client.intern({ instance, locators })).pipe(Effect.map((refs) => HashMap.fromIterable(Array.zip(locators, refs)))),
        launch: Effect.fnUntraced(function* <R2 = never>(payload: Parameters<typeof client.launch>[0], onLaunched: (launched: Launched) => Effect.Effect<void, never, R2> = () => Effect.void) {
            const { launched, failed, ...launchFacts } = yield* client.launch(payload).pipe(
                Stream.runFoldEffect(
                    () => ({
                        launched: Option.none<Launched>(),
                        state: Option.none<Instance['state']>(),
                        opened: Option.none<typeof AutomationRpcs.LaunchEvent.cases.opened.Type.reply>(),
                        activation: Option.none<typeof AutomationRpcs.LaunchEvent.cases.activated.Type.activation>(),
                        failed: Chunk.empty<AutomationError>(),
                    }),
                    (outcome, event) =>
                        AutomationRpcs.LaunchEvent.match(event, {
                            launched: (launchedEvent) => Effect.as(onLaunched(launchedEvent), { ...outcome, launched: Option.some(launchedEvent) }),
                            state: ({ state }) => Effect.succeed({ ...outcome, state: Option.some(state) }),
                            activated: ({ activation }) => Effect.succeed({ ...outcome, activation: Option.some(activation) }),
                            opened: ({ reply }) => Effect.succeed({ ...outcome, opened: Option.some(reply) }),
                            failed: ({ failure }) => Effect.succeed({ ...outcome, failed: Chunk.append(outcome.failed, failure) }),
                        }),
                ),
            );
            const failures = Chunk.toReadonlyArray(failed);
            const launchedEvent = yield* Effect.fromOption(launched, () =>
                Array.matchLeft(failures, {
                    onEmpty: () => AutomationError.of({ _tag: 'cancelled' }, `launch ${payload.url.href}`),
                    onNonEmpty: (first, rest) => {
                        const later = rest.map(Struct.get('message'));
                        return AutomationError.make({
                            ...Record.getSomes({ recoverySuggestion: Option.fromUndefinedOr(first.recoverySuggestion), cause: Option.fromUndefinedOr(first.cause) }),
                            ...Struct.pick(first, ['domain', 'reason']),
                            values: [...first.values, ...later],
                            message: [first.message, ...later].join('\n'),
                        });
                    },
                }),
            );
            return { ...launchedEvent, ...launchFacts, failed: failures };
        }),
        installed: inventory(installed),
        instances: {
            ...running,
            get latest() {
                return latest();
            },
        },
        follow,
        awaitExit: (instance: Instance['instance']) => follow(instance).pipe(Stream.dropWhile(Option.isNone), Stream.filter(Predicate.not(Option.exists(Instance.isRunning))), Stream.runHead, Effect.flatMap(Option.match({ onNone: () => ended, onSome: () => Effect.void }))),
        events: Stream.fromPubSub(events).pipe(untilEnded),
        observations: Stream.fromPubSub(observations).pipe(untilEnded),
        session: SubscriptionRef.get(session),
        connections: connections.pipe(untilEnded),
        ended,
    };
});

const make = (executable: string, options: Pick<ChildProcess.CommandOptions, 'forceKillAfter'> = {}) =>
    connectClient(executable.slice(executable.lastIndexOf('/') + 1), (onConnect, onTransientError) =>
        RpcClient.make(AutomationRpcs, { spanPrefix: 'AutomationClient' }).pipe(
            Effect.provideServiceEffect(
                RpcClient.Protocol,
                new ChildProcessTransport({
                    spawn: ChildProcess.make(executable, { stderr: 'pipe', ...options }).pipe(
                        Effect.provide(inheritProcess()),
                        Effect.map(({ stdin, stdout, stderr, exitCode }) => ({ stdin, stdout, stderr: Stream.tapSink(stderr, diagnostics), exitCode })),
                    ),
                }).makeProtocol({ retryTransientErrors: true, onTransientError }),
            ),
            Effect.provideService(RpcClient.ConnectionHooks, { onConnect, onDisconnect: Effect.void }),
            Effect.provide(RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

class AutomationClient extends Context.Service<AutomationClient>()('@rasm/macos-automation/client/AutomationClient', { make }) {
    static readonly layer = (...args: Parameters<typeof make>) => Layer.effect(AutomationClient, make(...args));

    static readonly layerHandlers = Layer.effect(
        AutomationClient,
        connectClient('handlers', (onConnect) => RpcTest.makeClient(AutomationRpcs, { spanPrefix: 'AutomationClient' }).pipe(Effect.tap(() => onConnect))),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationClient };
