import { spawn } from '@rasm/process/spawn';
import { Subprocess } from '@rasm/rpc/subprocess';
import { Array, Cause, Context, Deferred, type Duration, Effect, Fiber, Filter, Function, Layer, Number, Option, Path, Predicate, PubSub, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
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
    const set = Effect.fnUntraced(function* (value: A) {
        const done = Option.getOrUndefined(yield* Deferred.poll(ready));
        if (done === undefined) {
            const created = yield* SubscriptionRef.make(value);
            yield* Deferred.succeed(ready, created);
            return;
        }
        const ref = yield* done;
        yield* SubscriptionRef.set(ref, value);
    });
    return { set, ready: Deferred.await(ready) };
});

const onResult =
    <A, E>(subject: string, onSuccess: (value: A) => Effect.Effect<void>) =>
    ({ read }: { readonly read: Result.Result<A, E> }): Effect.Effect<void> =>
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
        instances: onResult('instances', snapshots.set),
        changed: onResult('event', (event) => Effect.asVoid(PubSub.publish(changes, event))),
        observed: (report) => Effect.asVoid(PubSub.publish(observations, report)),
        session: onResult('session', (value) => SubscriptionRef.set(sessionRef, Option.some(value))),
        pressure: onResult('pressure', (value) => SubscriptionRef.set(pressureRef, Option.some(value))),
    });
    const subscription = client.subscribe().pipe(Stream.catchIf(Predicate.mapInput(Predicate.not(Schema.is(Socket.SocketOpenError)), Struct.get('reason')), (error) => Stream.fromEffectDrain(Effect.logWarning('server connection ended, resubscribing', error))));
    const pushing = yield* connected.pipe(
        Stream.switchMap(Function.constant(subscription)),
        Stream.runForEach(
            Effect.fnUntraced(function* (pushed) {
                const decoded = yield* Effect.result(Schema.decodeEffect(Pushed)(pushed));
                if (Result.isFailure(decoded)) {
                    return yield* Effect.logError('server push decode failed', decoded.failure);
                }
                return yield* routed(decoded.success);
            }),
        ),
        Effect.forkScoped,
    );
    const ended = Effect.andThen(Fiber.join(pushing), Effect.never);
    const [listing, instances] = yield* Effect.raceFirst(Effect.all([listings.ready, snapshots.ready]), ended);
    return {
        ...client,
        launch: Effect.fnUntraced(function* <R>(payload: Parameters<typeof client.launch>[0], launching: (launched: typeof Launched.cases.launched.Type) => Effect.Effect<void, never, R>) {
            const events = yield* client.launch(payload).pipe(Stream.tap(Launched.matchOrElse({ launched: launching }, Function.constant(Effect.void))), Stream.runCollect);
            const launched = Array.last(Array.filterMap(events, Filter.tagged<typeof Launched.Type>()('launched')));
            const state = Option.map(Array.last(Array.filterMap(events, Filter.tagged<typeof Launched.Type>()('state'))), Struct.get('state'));
            const opened = Option.map(Array.last(Array.filterMap(events, Filter.tagged<typeof Launched.Type>()('opened'))), Struct.get('reply'));
            const failed = Array.map(Array.filterMap(events, Filter.tagged<typeof Launched.Type>()('failed')), Struct.get('failure'));
            const begun = Option.getOrUndefined(launched);
            if (begun === undefined) {
                const [head, ...rest] = failed;
                return yield* head === undefined ? ApplicationFailure.of('cancelled', `launch ${payload.url.href}`) : ApplicationFailure.of(head.reason, head.subject, [...head.values, ...rest.map(Struct.get('message'))]);
            }
            return { ...begun, state, opened, failed };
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
