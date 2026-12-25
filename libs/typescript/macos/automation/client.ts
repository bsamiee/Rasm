import { spawn } from '@rasm/process/child/spawn';
import { Subprocess } from '@rasm/rpc/transport/subprocess';
import { Array, Cause, Chunk, Context, Effect, Fiber, Layer, Number, Option, PubSub, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import type { ChildProcess } from 'effect/process';
import { RpcClient, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { Installation } from '#/application/installation';
import type { Instance } from '#/application/instance';
import type { InstanceEvent } from '#/application/instance-event';
import { AutomationError } from '#/errors';
import { AutomationRpcs } from '#/rpcs';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEvent = Schema.decodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const isOpenError = Schema.is(Socket.SocketOpenError);

// --- [TYPES] ---------------------------------------------------------------------------

class AutomationClient extends Context.Service<AutomationClient>()('@rasm/macos-automation/client/AutomationClient', {
    make: Effect.fnUntraced(function* (executable: string, options: Pick<ChildProcess.CommandOptions, 'forceKillAfter'> = {}) {
        const unread = { installed: Installation.Listing.make({ installations: [], unreadable: [] }), running: Array.empty<Instance>() };
        const [connections, installed, running, session, changes, observations] = yield* Effect.all([
            SubscriptionRef.make(0),
            SubscriptionRef.make(unread.installed),
            SubscriptionRef.make<readonly Instance[]>(unread.running),
            SubscriptionRef.make(Option.none<typeof AutomationRpcs.Session.Type>()),
            PubSub.unbounded<InstanceEvent>(),
            PubSub.unbounded<typeof AutomationRpcs.Event.cases.observed.Type>(),
        ]);
        const client = yield* RpcClient.make(AutomationRpcs, { spanPrefix: '@rasm/macos-automation/client/AutomationClient' }).pipe(
            Effect.provideServiceEffect(RpcClient.Protocol, Subprocess.makeProtocol(spawn([executable], { stderr: 'inherit', ...options }))),
            Effect.provideService(RpcClient.ConnectionHooks, { onConnect: SubscriptionRef.update(connections, Number.increment), onDisconnect: Effect.void }),
            Effect.provide(RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })),
        );
        const connected = SubscriptionRef.changes(connections).pipe(Stream.map(Number.max(1)), Stream.changes);
        const reading =
            <A>(subject: string, onSuccess: (value: A) => Effect.Effect<unknown>) =>
            ({ read }: { readonly read: Result.Result<A, unknown> }) =>
                Result.match(read, { onSuccess, onFailure: (failure) => Effect.logWarning(`${subject} read failed`, failure) });
        const receive = AutomationRpcs.Event.match({
            installations: (listing): Effect.Effect<unknown> => SubscriptionRef.set(installed, listing),
            instances: reading('instances', (instances) => SubscriptionRef.set(running, instances)),
            changed: reading('event', (event) => PubSub.publish(changes, event)),
            observed: (observed) => PubSub.publish(observations, observed),
            session: reading('session', (held) => SubscriptionRef.set(session, Option.some(held))),
        });
        const receiving = yield* connected.pipe(
            Stream.switchMap(() =>
                client.subscribe().pipe(
                    Stream.catchIf(
                        ({ reason }) => !isOpenError(reason),
                        (error) => Stream.fromEffectDrain(Effect.logWarning('server connection ended, resubscribing', error)),
                    ),
                ),
            ),
            Stream.runForEach((pushed) => decodeEvent(pushed).pipe(Effect.matchEffect({ onFailure: (error) => Effect.logError('server push decode failed', Cause.fail(error)), onSuccess: receive }))),
            Effect.forkScoped,
        );
        const ended = receiving.pipe(Fiber.join, Effect.andThen(Effect.never));
        const received = <A>(ref: SubscriptionRef.SubscriptionRef<A>, initial: A) =>
            SubscriptionRef.changes(ref).pipe(
                Stream.dropWhile((held) => held === initial),
                Stream.runHead,
            );
        yield* received(installed, unread.installed).pipe(Effect.andThen(received(running, unread.running)), Effect.raceFirst(ended));
        return {
            ...client,
            launch: Effect.fnUntraced(function* <R>(payload: Parameters<typeof client.launch>[0], onLaunched: (launched: typeof AutomationRpcs.Launch.cases.launched.Type) => Effect.Effect<void, never, R>) {
                const { launched, failed, ...settled } = yield* client.launch(payload).pipe(
                    Stream.tap(AutomationRpcs.Launch.matchOrElse({ launched: onLaunched }, () => Effect.void)),
                    Stream.runFold(
                        () => ({ launched: Option.none<typeof AutomationRpcs.Launch.cases.launched.Type>(), state: Option.none<Instance['state']>(), opened: Option.none<Schema.Json>(), failed: Chunk.empty<AutomationError>() }),
                        (held, event) =>
                            AutomationRpcs.Launch.match(event, {
                                launched: (begun) => ({ ...held, launched: Option.some(begun) }),
                                state: ({ state }) => ({ ...held, state: Option.some(state) }),
                                opened: ({ reply }) => ({ ...held, opened: Option.some(reply) }),
                                failed: ({ failure }) => ({ ...held, failed: Chunk.append(held.failed, failure) }),
                            }),
                    ),
                );
                const failures = Chunk.toReadonlyArray(failed);
                return yield* Effect.fromOption(launched).pipe(
                    Effect.mapBoth({
                        onSuccess: (begun) => ({ ...begun, ...settled, failed: failures }),
                        onFailure: () =>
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
                    }),
                );
            }),
            installed,
            running,
            changes: Stream.fromPubSub(changes),
            observations: Stream.fromPubSub(observations),
            session: SubscriptionRef.get(session),
            connected,
            ended: Effect.mapError(ended, (cause) => AutomationError.of({ _tag: 'ended' }, executable, { cause })),
        };
    }),
}) {
    static readonly layer = (...given: Parameters<typeof AutomationClient.make>) => Layer.effect(AutomationClient, AutomationClient.make(...given));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationClient };
