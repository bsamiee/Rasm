import { spawn } from '@rasm/process/child/spawn';
import { Subprocess } from '@rasm/rpc/transport/subprocess';
import { Array, Cause, Chunk, Context, Deferred, type Duration, Effect, Fiber, Function, Layer, Match, Number, Option, Path, Predicate, PubSub, Result, Schema, SchemaTransformation, Stream, Struct, SubscriptionRef } from 'effect';
import { Rpc, RpcClient, type RpcClientError, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { Action } from '#/action';
import { Event } from '#/application/event';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { Capture } from '#/capture';
import { AutomationError } from '#/errors';
import { Element } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';

// --- [MODELS] --------------------------------------------------------------------------

const { instance } = Instance.fields;
const Launched = Schema.TaggedUnion({ launched: { instance, identifier: Schema.String, created: Schema.Boolean, replacedOnDisk: Schema.optionalKey(Schema.Boolean) }, state: { state: Instance.State }, opened: { reply: Schema.Json }, failed: { failure: AutomationError.Stated } });
class DiagnosticsOutcome extends Schema.Opaque<DiagnosticsOutcome>()(
    Schema.Struct({ reports: Schema.Array(Instance.Report), samples: Schema.Array(Schema.URL), logs: Schema.Array(Schema.Struct({ file: Schema.String, text: Schema.String })), unified: Action.LogEntry.pipe(Schema.Array, AutomationError.Result), unreadable: Schema.Array(AutomationError.Stated) }),
) {}
const Diagnostics = Rpc.make('diagnostics', {
    payload: {
        application: Schema.optionalKey(Schema.Struct({ url: Schema.URL, instance: Schema.optionalKey(instance) })),
        folders: Schema.Array(Schema.Struct({ url: Schema.URL, glob: Schema.optionalKey(Schema.String) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
        since: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis))),
        limit: Schema.Int.check(Schema.isGreaterThan(0)),
        find: Schema.optionalKey(Schema.String),
    },
    success: DiagnosticsOutcome,
    error: AutomationError.Thrown,
});
const ActionRequest = Schema.Struct({ instance, steps: Schema.NonEmptyArray(Action.Step), record: Schema.optionalKey(Action.Recording), ...Action.Policy.fields });
const Act: Rpc.Rpc<'act', typeof ActionRequest, typeof Action.Outcome, typeof AutomationError.Thrown> = Rpc.make('act', { payload: ActionRequest, success: Action.Outcome, error: AutomationError.Thrown });
const Pushed = Schema.toCodecJson(Event);
const decodePushed = Schema.decodeEffect(Pushed);
const ApplicationRpcs = RpcGroup.make(
    Rpc.make('subscribe', { success: Schema.Json, stream: true }),
    Rpc.make('installations', { payload: { name: Schema.String }, success: Installation.Listing, error: AutomationError.Thrown }),
    Rpc.make('installation', { payload: { url: Schema.URL }, success: Installation, error: AutomationError.Thrown }),
    Rpc.make('pasteboard', { payload: { content: Schema.Boolean }, success: Action.Pasteboard, error: AutomationError.Thrown }),
    Rpc.make('watch', { payload: { instance, mode: Instance.ObservationMode }, success: Instance.Watched, error: AutomationError.Thrown }),
    Rpc.make('release', { payload: { instance } }),
    Rpc.make('interface', { payload: { instance, scope: Element.ReadScope, known: Schema.optionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), containers: Schema.Array(Element.Locator), labels: Schema.Array(Schema.String) })) }, success: Element.InterfaceTree, error: AutomationError.Thrown }),
    Rpc.make('query', { payload: { instance, query: InterfaceQuery }, success: InterfaceQuery.Results, error: AutomationError.Thrown }),
    Rpc.make('actions', { payload: { instance, ref: InterfaceQuery.Reference }, success: Schema.Array(InterfaceQuery.Action), error: AutomationError.Thrown }),
    Rpc.make('intern', { payload: { instance, locators: Schema.Array(Element.Locator) }, success: Schema.Array(Element.Ref), error: AutomationError.Thrown }),
    Rpc.make('installationsOpening', { payload: { document: Schema.URL }, success: Installation.Listing, error: AutomationError.Thrown }),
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
        error: AutomationError.Thrown,
        stream: true,
    }),
);
const InteractionRpcs = RpcGroup.make(
    Rpc.make('activate', { payload: { instance }, success: Instance.ActivationState, error: AutomationError.Thrown }),
    Rpc.make('quit', { payload: { instance, mode: Instance.QuitMode.pipe(Schema.withConstructorDefault(Effect.succeed('asking'))) }, success: Schema.Struct({ state: Instance.State, released: Schema.optionalKey(AutomationError.Stated) }), error: AutomationError.Thrown }),
    Rpc.make('dictionary', { payload: { url: Schema.URL }, success: Installation.Dictionary, error: AutomationError.Thrown }),
    Rpc.make('execute', { payload: { instance, arguments: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))) }, success: Schema.Struct({ reply: Schema.Json, written: Action.Written, released: Schema.optionalKey(AutomationError.Stated) }), error: AutomationError.Thrown }),
);
const CaptureRequest = Schema.Struct({ instance, ...Capture.fields });
const ScreenRequest = Schema.Struct(Struct.pick(Capture.fields, ['longestSide']));
const Scale = Rpc.make('scale', { payload: { image: Schema.Uint8Array, longestSide: Capture.LongestSide }, success: Schema.Struct({ png: Schema.Uint8Array, width: Schema.Int, height: Schema.Int }), error: AutomationError.Thrown });
const CaptureRpcs: RpcGroup.RpcGroup<Rpc.Rpc<'capture', typeof CaptureRequest, typeof Capture.Outcome, typeof AutomationError.Thrown> | Rpc.Rpc<'screen', typeof ScreenRequest, typeof Capture.Outcome, typeof AutomationError.Thrown> | typeof Scale> = RpcGroup.make(
    Rpc.make('capture', { payload: CaptureRequest, success: Capture.Outcome, error: AutomationError.Thrown }),
    Rpc.make('screen', { payload: ScreenRequest, success: Capture.Outcome, error: AutomationError.Thrown }),
    Scale,
);
const Rpcs: RpcGroup.RpcGroup<RpcGroup.Rpcs<typeof ApplicationRpcs | typeof InteractionRpcs | typeof CaptureRpcs> | typeof Act | typeof Diagnostics> = ApplicationRpcs.add(Act).merge(InteractionRpcs, CaptureRpcs).add(Diagnostics);

// --- [SERVICES] ------------------------------------------------------------------------

class AutomationClient extends Context.Service<AutomationClient, Effect.Success<ReturnType<typeof make>>>()('@rasm/macos-automation/client.node/AutomationClient') {
    static readonly Diagnostics = Diagnostics;
    static readonly Rpcs: typeof Rpcs = Rpcs;
    static readonly fromBundle = Effect.fnUntraced(function* (executable: string, forceKillAfter: Option.Option<Duration.Duration>) {
        const [path, started, connections] = yield* Effect.all([Path.Path, Deferred.make<AutomationClient['Service']>(), SubscriptionRef.make(0)]);
        const child = spawn([executable], { stderr: 'inherit', forceKillAfter: Option.getOrUndefined(forceKillAfter) });
        const linked = RpcClient.make(Rpcs, { spanPrefix: AutomationClient.key }).pipe(Effect.flatMap((client) => make(client, connections)));
        const hooks = Layer.succeed(RpcClient.ConnectionHooks)({ onConnect: SubscriptionRef.update(connections, Number.increment), onDisconnect: Effect.void });
        const protocol = Subprocess.layerProtocol(child).pipe(Layer.provide([hooks, RpcSerialization.layerNdJsonRpc({ maxBufferSize: 'unbounded' })]));
        return {
            layer: Layer.effect(AutomationClient, linked).pipe(
                Layer.provide(protocol),
                Layer.tap((context) => Deferred.succeed(started, Context.get(context, AutomationClient))),
            ),
            ended: Deferred.await(started).pipe(
                Effect.flatMap(Struct.get('ended')),
                Effect.mapError((cause) => AutomationError.of({ _tag: 'Ended' }, path.basename(executable), { cause })),
            ),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSocketOpenError = Schema.is(Socket.SocketOpenError);

const launchProgress = () => ({ launched: Option.none<typeof Launched.cases.launched.Type>(), state: Option.none<typeof Launched.cases.state.Type.state>(), opened: Option.none<typeof Launched.cases.opened.Type.reply>(), failures: Chunk.empty<typeof Launched.cases.failed.Type.failure>() });
const summarizeLaunch = Match.fn((...[, event]: [ReturnType<typeof launchProgress>, typeof Launched.Type]) => event).pipe(
    Match.tagsExhaustive({
        launched: (event, progress) => ({ ...progress, launched: Option.some(event) }),
        state: ({ state }, progress) => ({ ...progress, state: Option.some(state) }),
        opened: ({ reply }, progress) => ({ ...progress, opened: Option.some(reply) }),
        failed: ({ failure }, progress) => ({ ...progress, failures: Chunk.append(progress.failures, failure) }),
    }),
);

const firstRef = Effect.fnUntraced(function* <A>() {
    const ready = yield* Deferred.make<SubscriptionRef.SubscriptionRef<A>>();
    return {
        ready: Deferred.await(ready),
        set: (value: A) =>
            Deferred.poll(ready).pipe(
                Effect.flatMap(
                    Option.match({
                        onNone: () =>
                            SubscriptionRef.make(value).pipe(
                                Effect.tap((ref) => Deferred.succeed(ready, ref)),
                                Effect.asVoid,
                            ),
                        onSome: Effect.flatMap(SubscriptionRef.set(value)),
                    }),
                ),
            ),
    };
});

const onResult =
    <A, E>(subject: string, onSuccess: (value: A) => Effect.Effect<void>) =>
    ({ read }: { readonly read: Result.Result<A, E> }): Effect.Effect<void> =>
        Result.match(read, { onSuccess, onFailure: (failure) => Effect.logWarning(`${subject} read failed`, failure) });

const make = Effect.fnUntraced(function* (client: RpcClient.FromGroup<typeof Rpcs, RpcClientError.RpcClientError>, connections: SubscriptionRef.SubscriptionRef<number>) {
    const [listings, snapshots, sessionRef, changes, observations] = yield* Effect.all([
        firstRef<typeof Installation.Listing.Type>(),
        firstRef<Result.Result.Success<typeof Event.cases.instances.Type.read>>(),
        SubscriptionRef.make(Option.none<Result.Result.Success<typeof Event.cases.session.Type.read>>()),
        PubSub.unbounded<typeof Event.InstanceEvent.Type>(),
        PubSub.unbounded<typeof Event.cases.observed.Type>(),
    ]);
    const connected = SubscriptionRef.changes(connections).pipe(Stream.map(Number.max(1)), Stream.changes);
    const routed = Event.match({
        installations: listings.set,
        instances: onResult('instances', snapshots.set),
        changed: onResult('event', (event) => changes.pipe(PubSub.publish(event), Effect.asVoid)),
        observed: (report) => observations.pipe(PubSub.publish(report), Effect.asVoid),
        session: onResult('session', (value) => SubscriptionRef.set(sessionRef, Option.some(value))),
    });
    const subscription = client.subscribe().pipe(Stream.catchIf(Predicate.mapInput(Predicate.not(isSocketOpenError), Struct.get('reason')), (error) => Stream.fromEffectDrain(Effect.logWarning('server connection ended, resubscribing', error))));
    const pushing = yield* connected.pipe(
        Stream.switchMap(Function.constant(subscription)),
        Stream.runForEach((pushed) => decodePushed(pushed).pipe(Effect.matchEffect({ onFailure: (error) => Effect.logError('server push decode failed', Cause.fail(error)), onSuccess: routed }))),
        Effect.forkScoped,
    );
    const ended = pushing.pipe(Fiber.join, Effect.andThen(Effect.never));
    const [listing, instances] = yield* Effect.raceFirst(Effect.all([listings.ready, snapshots.ready]), ended);
    return {
        ...client,
        launch: Effect.fnUntraced(function* <R>(payload: Parameters<typeof client.launch>[0], launching: (launched: typeof Launched.cases.launched.Type) => Effect.Effect<void, never, R>) {
            const { launched, state, opened, failures } = yield* client.launch(payload).pipe(Stream.tap(Launched.matchOrElse({ launched: launching }, Function.constant(Effect.void))), Stream.runFold(launchProgress, summarizeLaunch));
            const failed = Chunk.toArray(failures);
            return yield* Option.match(launched, {
                onSome: (begun) => Effect.succeed({ ...begun, state, opened, failed }),
                onNone: () =>
                    Effect.fail(
                        Array.matchLeft(failed, {
                            onEmpty: () => AutomationError.of({ _tag: 'Cancelled' }, `launch ${payload.url.href}`),
                            onNonEmpty: (head, rest) => {
                                const messages = rest.map(Struct.get('message'));
                                return messages.length === 0
                                    ? head
                                    : AutomationError.make({
                                          reason: head.reason,
                                          values: [...head.values, ...messages],
                                          message: [head.message, ...messages].join('\n'),
                                          ...(head.recoverySuggestion !== undefined && { recoverySuggestion: head.recoverySuggestion }),
                                          ...(head.cause !== undefined && { cause: head.cause }),
                                      });
                            },
                        }),
                    ),
            });
        }),
        installed: listing,
        running: instances,
        changes: Stream.fromPubSub(changes),
        observations: Stream.fromPubSub(observations),
        session: SubscriptionRef.get(sessionRef),
        connected,
        ended,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationClient };
