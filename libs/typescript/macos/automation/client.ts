import { ProcessInheritance } from '@rasm/process/inheritance';
import { ChildProcessTransport } from '@rasm/rpc/transport/child-process';
import { Array, Cause, Chunk, Context, Effect, Fiber, HashMap, Layer, Number, Option, Predicate, PubSub, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEvent = Schema.decodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const isOpenError = Schema.is(Socket.SocketOpenError);
const afterFirst = <A>(ref: SubscriptionRef.SubscriptionRef<A>, placeholder: A) => SubscriptionRef.changes(ref).pipe(Stream.dropWhile((current) => current === placeholder));
const connectClient = Effect.fnUntraced(function* <R>(name: string, connect: (onConnect: Effect.Effect<void>) => Effect.Effect<RpcClient.FromGroup<typeof AutomationRpcs, RpcClientError.RpcClientError>, never, R>) {
    const placeholders = { installed: Installation.Listing.make({ installations: [], unreadable: [] }), instances: new Instances({ entries: [] }) };
    const [connectionCount, installed, instances, session, events, observations] = yield* Effect.all([
        SubscriptionRef.make(0),
        SubscriptionRef.make(placeholders.installed),
        SubscriptionRef.make(placeholders.instances),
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
        installations: (listing): Effect.Effect<unknown> => SubscriptionRef.set(installed, listing),
        instances: handleRead('instances', (entries) => SubscriptionRef.set(instances, new Instances({ entries }))),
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
    const ended = eventFiber.pipe(Fiber.join, Effect.andThen(Effect.never));
    yield* afterFirst(connectionCount, 0).pipe(Stream.runHead, Effect.raceFirst(ended));
    const inventory = <A>(ref: SubscriptionRef.SubscriptionRef<A>, placeholder: A) => {
        const changes = afterFirst(ref, placeholder);
        const get = Effect.flatMap(SubscriptionRef.get(ref), (current) => current === placeholder ? changes.pipe(Stream.runHead, Effect.andThen(SubscriptionRef.get(ref)), Effect.raceFirst(Effect.orDie(ended))) : Effect.succeed(current));
        return { get, changes };
    };
    const running = inventory(instances, placeholders.instances);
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
        installed: inventory(installed, placeholders.installed),
        instances: running,
        follow,
        awaitExit: (instance: Instance['instance']) => follow(instance).pipe(Stream.dropWhile(Option.isNone), Stream.filter(Predicate.not(Option.exists(Instance.isRunning))), Stream.runHead, Effect.asVoid),
        events: Stream.fromPubSub(events),
        observations: Stream.fromPubSub(observations),
        session: SubscriptionRef.get(session),
        connections,
        ended: Effect.mapError(ended, (cause) => AutomationError.of({ _tag: 'ended' }, name, { cause })),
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
