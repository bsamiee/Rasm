import { inheritProcess } from '@rasm/process/inheritance';
import { ChildProcessTransport } from '@rasm/rpc/transport/child-process';
import { Array, Cause, Channel, Chunk, Context, Deferred, Effect, Fiber, Function, HashMap, Layer, LogLevel, Match, Number, Option, Predicate, PubSub, Record, Result, Schema, Sink, Stream, Struct, SubscriptionRef } from 'effect';
import { ChildProcess } from 'effect/process';
import { RpcClient, type RpcClientError, RpcSerialization, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import type { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import type { InstanceEvent } from '#/application/instance-event';
import { Instances } from '#/application/instances';
import { AutomationError } from '#/errors';
import { AutomationRpcs } from '#/rpcs';

// --- [TYPES] ---------------------------------------------------------------------------

type Launched = typeof AutomationRpcs.LaunchEvent.cases.launched.Type;
type Inventory<A> = Option.Option<Result.Result<A, typeof AutomationError.Thrown.Type>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEvent = Schema.decodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const severities = new Map(LogLevel.values.filter((level) => level !== 'All' && level !== 'None').map((level) => [level.toUpperCase(), level] as const));
const decodeDiagnostic = Schema.decodeOption(Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ severity_text: Schema.String, body: Schema.String }), [Schema.Record(Schema.String, Schema.Json)])));
const logDiagnostic = (line: string) => Option.match(decodeDiagnostic(line), { onNone: () => (line.length === 0 ? Effect.void : Effect.logWarning(line)), onSome: ({ body, ...fields }) => Effect.logWithLevel(severities.get(fields.severity_text) ?? 'Warn')(body).pipe(Effect.annotateLogs(fields)) });
const diagnostics = Channel.decodeText<never, void>().pipe(Channel.pipeTo(Channel.splitLines<never, void>()), Channel.pipeTo(Sink.toChannel(Sink.forEach(logDiagnostic))), Sink.fromChannel);
const reconnecting = Schema.is(Schema.Union([Socket.SocketCloseError, Socket.SocketReadError]));
const publish = <A>(inventory: SubscriptionRef.SubscriptionRef<Inventory<A>>, read: Result.Result<A, typeof AutomationError.Thrown.Type>) => SubscriptionRef.updateSome(inventory, (current) => (Result.isFailure(read) && Option.exists(current, Result.isSuccess) ? Option.none() : read.pipe(Option.some, Option.some)));
const connectClient = Effect.fnUntraced(function* <R>(name: string, connect: (onConnect: Effect.Effect<void>, onOpenError: (error: RpcClientError.RpcClientError) => Effect.Effect<void>) => Effect.Effect<RpcClient.FromGroup<typeof AutomationRpcs, RpcClientError.RpcClientError>, never, R>) {
    const [connectionCount, openFailure, installed, instances, session, events, observations] = yield* Effect.all([
        SubscriptionRef.make(0),
        Deferred.make<never, RpcClientError.RpcClientError>(),
        SubscriptionRef.make<Inventory<typeof Installation.Listing.Type>>(Option.none()),
        SubscriptionRef.make<Inventory<Instances>>(Option.none()),
        SubscriptionRef.make(Option.none<typeof AutomationRpcs.LoginSession.Type>()),
        PubSub.unbounded<InstanceEvent>(),
        PubSub.unbounded<typeof AutomationRpcs.Event.cases.observed.Type>(),
    ]);
    const client = yield* connect(SubscriptionRef.update(connectionCount, Number.increment), (error) => Effect.asVoid(Deferred.fail(openFailure, error)));
    const connections = SubscriptionRef.changes(connectionCount).pipe(Stream.filter(Number.isGreaterThan(0)));
    const openingFailed = Deferred.await(openFailure);
    yield* connections.pipe(Stream.runHead, Effect.raceFirst(openingFailed));
    const handleRead =
        <A>(subject: string, onSuccess: (value: A) => Effect.Effect<unknown>) =>
        ({ read }: { readonly read: Result.Result<A, unknown> }) =>
            Result.match(read, { onSuccess, onFailure: (failure) => Effect.logWarning(`${subject} read failed`, Cause.fail(failure)) });
    const handleEvent = AutomationRpcs.Event.match({
        installations: ({ installations, unreadable }) => publish(installed, Result.succeed({ installations, unreadable })),
        instances: ({ read }) =>
            Effect.andThen(
                Result.match(read, { onSuccess: () => Effect.void, onFailure: (failure) => Effect.logWarning('instances read failed', Cause.fail(failure)) }),
                publish(
                    instances,
                    Result.map(read, (entries) => new Instances({ entries })),
                ),
            ),
        changed: handleRead('event', (event) => PubSub.publish(events, event)),
        observed: (observation) => PubSub.publish(observations, observation),
        session: handleRead('session', (state) => SubscriptionRef.set(session, Option.some(state))),
    });
    const handlePush = (pushed: Schema.Json) =>
        decodeEvent(pushed).pipe(
            Effect.matchEffect({
                onSuccess: handleEvent,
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
            }),
        );
    const disconnected = AutomationError.of({ _tag: 'ended' }, name);
    const eventFiber = yield* connections.pipe(
        Stream.switchMap(() =>
            client.subscribe().pipe(
                Stream.tap(handlePush),
                Stream.onEnd(Effect.fail(disconnected)),
                Stream.ensuring(Effect.all([SubscriptionRef.set(installed, Option.none()), SubscriptionRef.set(instances, Option.none()), SubscriptionRef.set(session, Option.none())])),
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
    const ended = Effect.andThen(Fiber.join(eventFiber), Effect.fail(disconnected));
    const untilEnded = Stream.interruptWhen(Effect.ignore(ended));
    const inventory = <A>(ref: SubscriptionRef.SubscriptionRef<Inventory<A>>) => {
        const reads = SubscriptionRef.changes(ref).pipe(Stream.filterMap(Result.fromOption(Function.constVoid)));
        const first = reads.pipe(Stream.runHead, Effect.flatMap(Effect.fromOption(() => disconnected)), Effect.flatMap(Effect.fromResult), Effect.raceFirst(ended));
        return { get: Effect.flatMap(SubscriptionRef.get(ref), Option.match({ onNone: () => first, onSome: Effect.fromResult })), changes: reads.pipe(Stream.filterMap(Function.identity), untilEnded) };
    };
    const running = inventory(instances);
    const follow = (instance: Instance['instance']) => running.changes.pipe(Stream.map((current) => current.get(instance)));
    return {
        ...client,
        intern: ({ instance, locators }: Parameters<typeof client.intern>[0]) => (Array.isReadonlyArrayEmpty(locators) ? Effect.succeed([]) : client.intern({ instance, locators })).pipe(Effect.map((refs) => HashMap.fromIterable(Array.zip(locators, refs)))),
        launch: Effect.fnUntraced(function* <R2 = never>(payload: Parameters<typeof client.launch>[0], onLaunched: (launched: Launched) => Effect.Effect<void, never, R2> = () => Effect.void) {
            const { launched, failed, ...launchFacts } = yield* client.launch(payload).pipe(
                Stream.tap(AutomationRpcs.LaunchEvent.matchOrElse({ launched: onLaunched }, () => Effect.void)),
                Stream.runFold(
                    () => ({
                        launched: Option.none<Launched>(),
                        state: Option.none<Instance['state']>(),
                        opened: Option.none<typeof AutomationRpcs.LaunchEvent.cases.opened.Type.reply>(),
                        activation: Option.none<typeof AutomationRpcs.LaunchEvent.cases.activated.Type.activation>(),
                        failed: Chunk.empty<AutomationError>(),
                    }),
                    (outcome, event) =>
                        AutomationRpcs.LaunchEvent.match(event, {
                            launched: (launchedEvent) => ({ ...outcome, launched: Option.some(launchedEvent) }),
                            state: ({ state }) => ({ ...outcome, state: Option.some(state) }),
                            activated: ({ activation }) => ({ ...outcome, activation: Option.some(activation) }),
                            opened: ({ reply }) => ({ ...outcome, opened: Option.some(reply) }),
                            failed: ({ failure }) => ({ ...outcome, failed: Chunk.append(outcome.failed, failure) }),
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
        instances: running,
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
