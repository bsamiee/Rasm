import { spawn } from '@rasm/process/spawn';
import { Subprocess } from '@rasm/rpc/subprocess';
import { Array, Cause, Context, Deferred, type Duration, Effect, Fiber, Layer, Number, Option, Path, PubSub, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { Rpc, RpcClient, type RpcClientError, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { Action } from '#/action';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { Capture } from '#/capture';
import { Element } from '#/element';
import { Event } from '#/event';
import { ApplicationFailure } from '#/failure';

// --- [MODELS] --------------------------------------------------------------------------

const { instance } = Instance.fields;
const Launched = Schema.TaggedUnion({
    launched: { instance, identifier: Schema.String, created: Schema.Boolean, replacedOnDisk: Schema.optionalKey(Schema.Boolean) },
    state: { state: Instance.State },
    opened: { reply: Schema.Json },
    failed: { failure: ApplicationFailure.Stated },
});
const Diagnostics = Schema.Struct({
    application: Schema.optionalKey(Schema.Struct({ url: Schema.URL, instance: Schema.optionalKey(instance) })),
    folders: Schema.Array(Schema.Struct({ url: Schema.URL, glob: Schema.optionalKey(Schema.String) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    since: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    limit: Schema.Int.check(Schema.isGreaterThan(0)),
    find: Schema.optionalKey(Schema.String),
});
const Pushed = Schema.toCodecJson(Event);
const AutomationRpcs = RpcGroup.make(
    Rpc.make('subscribe', { success: Schema.Json, stream: true }),
    Rpc.make('installations', { payload: { name: Schema.String }, success: Installation.Listing, error: ApplicationFailure.Thrown }),
    Rpc.make('installation', { payload: { url: Schema.URL }, success: Installation, error: ApplicationFailure.Thrown }),
    Rpc.make('pasteboard', { payload: { content: Schema.Boolean }, success: Action.Pasteboard, error: ApplicationFailure.Thrown }),
    Rpc.make('watch', { payload: { instance, mode: Instance.ObservationMode }, success: Instance.Watched, error: ApplicationFailure.Thrown }),
    Rpc.make('release', { payload: { instance } }),
    Rpc.make('interface', {
        payload: { instance, scope: Element.ReadScope, known: Schema.optionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), containers: Schema.Array(Element.Locator), labels: Schema.Array(Schema.String) })) },
        success: Element.InterfaceTree,
        error: ApplicationFailure.Thrown,
    }),
    Rpc.make('intern', { payload: { instance, locators: Schema.Array(Element.Locator) }, success: Schema.Array(Element.Ref), error: ApplicationFailure.Thrown }),
    Rpc.make('installationsOpening', { payload: { document: Schema.URL }, success: Installation.Listing, error: ApplicationFailure.Thrown }),
    Rpc.make('launch', {
        payload: {
            url: Schema.URL,
            documents: Schema.Array(Schema.URL).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
            arguments: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
            environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
            new: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
            opening: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
        },
        success: Launched,
        error: ApplicationFailure.Thrown,
        stream: true,
    }),
    Rpc.make('act', { payload: { instance, steps: Schema.NonEmptyArray(Action.Step), record: Schema.optionalKey(Action.Record) }, success: Action.Outcome, error: ApplicationFailure.Thrown }),
    Rpc.make('activate', { payload: { instance }, success: Instance.ActivationState, error: ApplicationFailure.Thrown }),
    Rpc.make('quit', {
        payload: { instance, mode: Instance.QuitMode.pipe(Schema.withConstructorDefault(Effect.succeed('asking'))) },
        success: Schema.Struct({ state: Instance.State, released: Schema.optionalKey(ApplicationFailure.Stated) }),
        error: ApplicationFailure.Thrown,
    }),
    Rpc.make('dictionary', { payload: { url: Schema.URL }, success: Installation.Dictionary, error: ApplicationFailure.Thrown }),
    Rpc.make('execute', {
        payload: { instance, arguments: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))) },
        success: Schema.Struct({ reply: Schema.Json, written: Action.Written, released: Schema.optionalKey(ApplicationFailure.Stated) }),
        error: ApplicationFailure.Thrown,
    }),
    Rpc.make('capture', { payload: { instance, ...Capture.fields }, success: Capture.Result, error: ApplicationFailure.Thrown }),
    Rpc.make('scale', {
        payload: { image: Schema.Uint8Array, longestSide: Schema.Int.check(Schema.isGreaterThan(0)) },
        success: Schema.Struct({ png: Schema.Uint8Array, width: Schema.Int, height: Schema.Int }),
        error: ApplicationFailure.Thrown,
    }),
    Rpc.make('diagnostics', {
        payload: Diagnostics.fields,
        success: Schema.Struct({
            reports: Schema.Array(Instance.Report),
            samples: Schema.Array(Schema.URLFromString),
            logs: Schema.Array(Schema.Struct({ file: Schema.String, text: Schema.String })),
            unified: Action.LogEntry.pipe(Schema.Array, ApplicationFailure.read),
            unreadable: Schema.Array(ApplicationFailure.Module),
        }),
        error: ApplicationFailure.Thrown,
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class AutomationClient extends Context.Service<AutomationClient, Effect.Success<ReturnType<typeof make>>>()('@rasm/macos-automation/client/AutomationClient') {
    static readonly Diagnostics = Diagnostics;
    static readonly fromBundle = Effect.fnUntraced(function* (executable: string, forceKillAfter: Option.Option<Duration.Duration>) {
        const [path, started, connections] = yield* Effect.all([Path.Path, Deferred.make<AutomationClient['Service']>(), SubscriptionRef.make(0)]);
        const child = spawn([executable], { stderr: 'inherit', forceKillAfter: Option.getOrUndefined(forceKillAfter) });
        const linked = RpcClient.make(AutomationRpcs, { spanPrefix: AutomationClient.key }).pipe(Effect.flatMap((client) => make(client, connections)));
        const hooks = Layer.succeed(RpcClient.ConnectionHooks)({ onConnect: SubscriptionRef.update(connections, Number.increment), onDisconnect: Effect.void });
        const protocol = Subprocess.layerProtocol(child).pipe(Layer.provide([hooks, RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })]));
        return {
            layer: Layer.effect(AutomationClient, linked).pipe(
                Layer.provide(protocol),
                Layer.tap((context) => Deferred.succeed(started, Context.get(context, AutomationClient))),
            ),
            ended: Deferred.await(started).pipe(
                Effect.flatMap(Struct.get('ended')),
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${path.basename(executable)} ended before answering`)),
            ),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const firstRef = Effect.fnUntraced(function* <A>() {
    const ready = yield* Deferred.make<SubscriptionRef.SubscriptionRef<A>>();
    const set = (value: A): Effect.Effect<void> =>
        Deferred.poll(ready).pipe(
            Effect.flatMap(
                Option.match({
                    onNone: () =>
                        SubscriptionRef.make(value).pipe(
                            Effect.tap((created) => Deferred.succeed(ready, created)),
                            Effect.asVoid,
                        ),
                    onSome: (done) => Effect.flatMap(done, (ref) => SubscriptionRef.set(ref, value)),
                }),
            ),
        );
    return { set, ready: Deferred.await(ready) };
});

const onResult = <A, E>(subject: string, read: Result.Result<A, E>, onSuccess: (value: A) => Effect.Effect<void>): Effect.Effect<void> =>
    Result.match(read, {
        onSuccess,
        onFailure: (failure) => Effect.logWarning(`${subject} read failed`, failure),
    });

const make = Effect.fnUntraced(function* (client: RpcClient.FromGroup<typeof AutomationRpcs, RpcClientError.RpcClientError>, connections: SubscriptionRef.SubscriptionRef<number>) {
    const [listings, snapshots, sessionRef, pressureRef, changes, observations] = yield* Effect.all([
        firstRef<typeof Installation.Listing.Type>(),
        firstRef<Result.Result.Success<typeof Event.cases.instances.Type.read>>(),
        SubscriptionRef.make(Option.none<Result.Result.Success<typeof Event.cases.session.Type.read>>()),
        SubscriptionRef.make(Option.none<Result.Result.Success<typeof Event.cases.pressure.Type.read>>()),
        PubSub.unbounded<typeof Event.InstanceEvent.Type>(),
        PubSub.unbounded<typeof Event.cases.observed.Type>(),
    ]);
    const connected = SubscriptionRef.changes(connections).pipe(Stream.map(Number.max(1)), Stream.changes);
    const routed = Event.match({
        installations: listings.set,
        instances: ({ read }) => onResult('instances', read, snapshots.set),
        changed: ({ read }) => onResult('event', read, (event) => Effect.asVoid(PubSub.publish(changes, event))),
        observed: (report) => Effect.asVoid(PubSub.publish(observations, report)),
        session: ({ read }) => onResult('session', read, (value) => SubscriptionRef.set(sessionRef, Option.some(value))),
        pressure: ({ read }) => onResult('pressure', read, (value) => SubscriptionRef.set(pressureRef, Option.some(value))),
    });
    const pushing = yield* connected.pipe(
        Stream.switchMap(() =>
            client.subscribe().pipe(
                Stream.catchIf(
                    ({ reason }) => !Schema.is(Socket.SocketOpenError)(reason),
                    (error) => Stream.fromEffectDrain(Effect.logWarning('server connection ended, resubscribing', error)),
                ),
            ),
        ),
        Stream.runForEach((pushed) => Effect.matchEffect(Schema.decodeEffect(Pushed)(pushed), { onFailure: (issue) => Effect.logError('server push decode failed', issue), onSuccess: routed })),
        Effect.forkScoped,
    );
    const ended = Effect.andThen(Fiber.join(pushing), Effect.never);
    const [listing, instances] = yield* Effect.raceFirst(Effect.all([listings.ready, snapshots.ready]), ended);
    return {
        ...client,
        launch: Effect.fnUntraced(function* <R>(payload: Parameters<typeof client.launch>[0], launching: (launched: typeof Launched.cases.launched.Type) => Effect.Effect<void, never, R>) {
            const { launched, ...outcome } = yield* client.launch(payload).pipe(
                Stream.tap(Launched.matchOrElse({ launched: launching }, () => Effect.void)),
                Stream.runFold(
                    () => ({
                        launched: Option.none<typeof Launched.cases.launched.Type>(),
                        state: Option.none<typeof Instance.State.Type>(),
                        opened: Option.none<Schema.Json>(),
                        failed: Array.empty<ApplicationFailure>(),
                    }),
                    (folded, event) =>
                        Launched.match(event, {
                            launched: (begun) => ({ ...folded, launched: Option.some(begun) }),
                            state: ({ state }) => ({ ...folded, state: Option.some(state) }),
                            opened: ({ reply }) => ({ ...folded, opened: Option.some(reply) }),
                            failed: ({ failure }) => ({ ...folded, failed: Array.append(folded.failed, failure) }),
                        }),
                ),
            );
            const refused = Array.match(outcome.failed, {
                onEmpty: () => ApplicationFailure.of('cancelled', `launch ${payload.url.href}`),
                onNonEmpty: ([head, ...rest]) => ApplicationFailure.of(head.reason, head.subject, [...head.values, ...rest.map(({ message }) => message)]),
            });
            const begun = yield* Effect.fromOption(launched, () => refused);
            return { ...begun, ...outcome };
        }),
        installed: listing,
        running: instances,
        changes: Stream.fromPubSub(changes),
        observations: Stream.fromPubSub(observations),
        session: SubscriptionRef.get(sessionRef),
        pressure: SubscriptionRef.get(pressureRef),
        connected,
        ended,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationClient };
