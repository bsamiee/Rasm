import { ProcessInheritance } from '@rasm/process/inheritance';
import { ChildProcessTransport } from '@rasm/rpc/transport/child-process';
import { Array, Cause, Chunk, Context, Effect, Fiber, Function, HashMap, Layer, Number, Option, Predicate, PubSub, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { ChildProcess } from 'effect/process';
import { RpcClient, type RpcClientError, RpcSerialization, RpcTest } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import type { InstanceEvent } from '#/application/instance-event';
import { Instances } from '#/application/instances';
import { AutomationError } from '#/errors';
import { AutomationRpcs } from '#/rpcs';

// --- [TYPES] ---------------------------------------------------------------------------

type Launched = typeof AutomationRpcs.LaunchEvent.cases.launched.Type;
type Inventory<A> = Option.Option<Result.Result<A, AutomationError>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEvent = Schema.decodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const isOpenError = Schema.is(Socket.SocketOpenError);
const connectClient = Effect.fnUntraced(function* <R>(name: string, connect: (onConnect: Effect.Effect<void>) => Effect.Effect<RpcClient.FromGroup<typeof AutomationRpcs, RpcClientError.RpcClientError>, never, R>) {
    const [connectionCount, installed, instances, session, events, observations] = yield* Effect.all([
        SubscriptionRef.make(0),
        SubscriptionRef.make<Inventory<typeof Installation.Listing.Type>>(Option.none()),
        SubscriptionRef.make<Inventory<Instances>>(Option.none()),
        SubscriptionRef.make(Option.none<typeof AutomationRpcs.LoginSession.Type>()),
        PubSub.unbounded<InstanceEvent>(),
        PubSub.unbounded<typeof AutomationRpcs.Event.cases.observed.Type>(),
    ]);
    const client = yield* connect(SubscriptionRef.update(connectionCount, Number.increment));
    const connections = SubscriptionRef.changes(connectionCount).pipe(Stream.map(Number.max(1)), Stream.changes);
    const handleRead =
        <A>(subject: string, onSuccess: (value: A) => Effect.Effect<unknown>) =>
        ({ read }: { readonly read: Result.Result<A, unknown> }) =>
            Result.match(read, { onSuccess, onFailure: (failure) => Effect.logWarning(`${subject} read failed`, failure) });
    const handleEvent = AutomationRpcs.Event.match({
        installations: (listing): Effect.Effect<unknown> => SubscriptionRef.set(installed, Option.some(Result.succeed(listing))),
        instances: ({ read }) => Result.match(read, {
            onSuccess: (entries) => SubscriptionRef.set(instances, Option.some(Result.succeed(new Instances({ entries })))),
            onFailure: (failure) => {
                const unread = failure instanceof AutomationError ? failure : AutomationError.make({ domain: failure.name, reason: { _tag: 'reported', code: failure.reason._tag }, message: failure.message, cause: failure });
                return Effect.andThen(Effect.logWarning('instances read failed', failure), SubscriptionRef.updateSome(instances, (current) => Option.exists(current, Result.isSuccess) ? Option.none() : Option.some(Option.some(Result.fail(unread)))));
            },
        }),
        changed: handleRead('event', (event) => PubSub.publish(events, event)),
        observed: (observation) => PubSub.publish(observations, observation),
        session: handleRead('session', (state) => SubscriptionRef.set(session, Option.some(state))),
    });
    const eventFiber = yield* connections.pipe(
        Stream.switchMap(() =>
            client.subscribe().pipe(
                Stream.catchIf(
                    ({ reason }) => !isOpenError(reason),
                    (error) => Stream.fromEffectDrain(Effect.logWarning('server connection ended, resubscribing', error)),
                ),
            ),
        ),
        Stream.runForEach((pushed) => decodeEvent(pushed).pipe(Effect.matchEffect({ onFailure: (error) => Effect.logError('server push decode failed', Cause.fail(error)), onSuccess: handleEvent }))),
        Effect.forkScoped,
    );
    const stopped = eventFiber.pipe(Fiber.join, Effect.andThen(Effect.never));
    yield* SubscriptionRef.changes(connectionCount).pipe(Stream.filter(Number.isGreaterThan(0)), Stream.runHead, Effect.raceFirst(stopped));
    const ended = Effect.mapError(stopped, (cause) => AutomationError.of({ _tag: 'ended' }, name, { cause }));
    const untilEnded = Stream.interruptWhen(Effect.ignore(ended));
    const inventory = <A>(ref: SubscriptionRef.SubscriptionRef<Inventory<A>>) => {
        const reads = SubscriptionRef.changes(ref).pipe(Stream.filterMap(Result.fromOption(Function.constVoid)));
        const first = reads.pipe(Stream.runHead, Effect.flatMap(Effect.fromOption(() => AutomationError.of({ _tag: 'ended' }, name))), Effect.flatMap(Effect.fromResult), Effect.raceFirst(ended));
        return {
            get: Effect.flatMap(SubscriptionRef.get(ref), Option.match({ onNone: () => first, onSome: Effect.fromResult })),
            changes: reads.pipe(Stream.filterMap(Function.identity), untilEnded),
        };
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
        awaitExit: (instance: Instance['instance']) => follow(instance).pipe(
            Stream.dropWhile(Option.isNone),
            Stream.filter(Predicate.not(Option.exists(Instance.isRunning))),
            Stream.runHead,
            Effect.flatMap(Option.match({ onNone: () => ended, onSome: () => Effect.void })),
        ),
        events: Stream.fromPubSub(events).pipe(untilEnded),
        observations: Stream.fromPubSub(observations).pipe(untilEnded),
        session: SubscriptionRef.get(session),
        connections: connections.pipe(untilEnded),
        ended,
    };
});
const make = (executable: string, options: Pick<ChildProcess.CommandOptions, 'forceKillAfter'> = {}) =>
    connectClient(executable.slice(executable.lastIndexOf('/') + 1), (onConnect) =>
        RpcClient.make(AutomationRpcs, { spanPrefix: 'AutomationClient' }).pipe(
            Effect.provideServiceEffect(RpcClient.Protocol, new ChildProcessTransport({ spawn: ChildProcess.make(executable, { stderr: 'inherit', ...options }).pipe(Effect.provide(ProcessInheritance.layer())) }).makeProtocol()),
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
