import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeServices';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { Target } from '@rasm/automation-tools/target';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { AutomationTools } from '@rasm/automation-tools/tools';
import { DarwinHost } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Context, DateTime, Deferred, Effect, type Exit, Fiber, FiberDiagnostics, FileSystem, Layer, Option, Queue, Ref, Result, Schema, type Scope, Stream, Struct, SubscriptionRef } from 'effect';
import { McpProtocol, type McpSchema, McpTest, Tool, Toolkit } from 'effect/ai';
import { KeyValueStore } from 'effect/persistence';
import type { Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type ToolServices = Target | AutomationClient | InterfaceMaps;

const Answer = Schema.StructWithRest(Schema.Struct({ handle: Schema.optionalKey(Schema.String), notices: Schema.Array(Schema.Json).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }), [Schema.Record(Schema.String, Schema.Json)]);
const Probe = Toolkit.make(Tool.make('probe', { description: 'Runs a tool of the program that serves the others', success: Schema.Struct({ complete: Schema.Boolean }), dependencies: [Handle] }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAnswer = Schema.decodeUnknownEffect(Answer);
const decodeEntry = Schema.decodeUnknownSync(InterfaceMap.Entry);
const decodeRefusal = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ failure: Schema.String, handle: Schema.optionalKey(Schema.String) })));
const encodeEvent = Schema.encodeEffect(Schema.toCodecJson(AutomationRpcs.Event));

// --- [FIXTURES] ------------------------------------------------------------------------

const bundle = new URL('file:///Applications/Sketchbook.app/');
const installation = ApplicationCatalog.Application.make({ url: bundle, identifier: 'test.sketchbook', name: 'Sketchbook', product: 'test.sketchbook', channel: Option.none(), drivenBy: Option.none(), activationPolicy: 'regular' });
const ordinaryPressure = Effect.succeed({ memory: { pressure: 'DISPATCH_MEMORYPRESSURE_NORMAL', freePercentage: 61 }, thermal: 'kOSThermalPressureLevelNominal', loadAdvisory: {}, lowPowerMode: false } as const);

const window = Instance.State.cases.running.fields.windows.value.make({
    number: 7,
    frame: [
        [100, 200],
        [240, 160],
    ],
    onScreen: true,
    presented: true,
    kind: 'window',
    container: 1,
});

const instance = Instance.Watched.make({
    instance: Instance.fields.instance.make('123@456'),
    identifier: installation.identifier,
    name: installation.name,
    url: bundle,
    language: 'en',
    referenceScope: '00000000-0000-4000-8000-000000000042',
    state: Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [window] }),
    listeningPorts: Result.succeed([]),
});

const failUnexpected = () => Effect.die(new Error('unexpected host call'));
const stats = ({ first = '2026-01-01T00:00:00Z', ...fields }: { readonly first?: string; readonly lastBuild?: string } = {}) => ({ seen: 1, absent: { openings: 0, chance: 1, last: first }, first, last: first, lastOpened: first, ...fields });

const open: (options?: {
    readonly running?: readonly Instance[];
    readonly map?: InterfaceMap;
    readonly folder?: string;
    readonly updateClient?: (client: AutomationClient['Service']) => AutomationClient['Service'];
    readonly read?: (scope: typeof InterfaceTree.Scope.Type) => Effect.Effect<InterfaceTree, AutomationError>;
    readonly client?: { readonly [R in Exclude<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' | 'subscribe' }> as R['_tag']]?: (payload: Rpc.Payload<R>) => Effect.Effect<Rpc.Success<R>, Rpc.Error<R>> } & {
        readonly launch?: (payload: Rpc.Payload<Extract<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' }>>) => Stream.Stream<typeof AutomationRpcs.LaunchEvent.Type>;
    };
    readonly installed?: readonly Installation[];
    readonly session?: typeof AutomationRpcs.LoginSession.Type;
    readonly pressure?: DarwinHost['Service']['pressure'];
    readonly toolkit?: Parameters<typeof AutomationToolkit.layerNoDeps>[0];
    readonly limits?: Partial<(typeof AutomationTools.Limits)['Service']>;
    readonly store?: Layer.Layer<KeyValueStore.KeyValueStore>;
    readonly handle?: string;
}) => Effect.Effect<
    {
        readonly call: (name: string, given?: Readonly<Record<string, Schema.Json>>) => Effect.Effect<Pick<McpSchema.CallToolResult, 'content'> & { readonly value: Readonly<Record<string, Schema.Json>>; readonly notices: readonly Schema.Json[]; readonly handle: string }, Error | McpSchema.McpErrorBase>;
        readonly run: <A, E>(task: Effect.Effect<A, E, Handle | ToolServices>, session?: Ref.Ref<Option.Option<string>>) => Effect.Effect<{ readonly value: A; readonly notices: readonly Schema.Json[] }, E | Error | McpSchema.McpErrorBase>;
        readonly client: McpTest.Client;
        readonly list: (rows: readonly Instance[]) => Effect.Effect<void>;
        readonly refuse: (failure: AutomationError) => Effect.Effect<void>;
        readonly publish: (event: InstanceEvent, referenceScope?: string) => Effect.Effect<void>;
        readonly folder: string;
        readonly watches: SubscriptionRef.SubscriptionRef<readonly Parameters<AutomationClient['Service']['watch']>[0][]>;
    },
    Error,
    Scope.Scope
> = Effect.fnUntraced(function* ({
    running = [instance],
    installed = [installation],
    map,
    folder: existing,
    read = () => Effect.succeed({ sequence: 0, elements: [] }),
    client: answers = {},
    updateClient,
    session,
    pressure = ordinaryPressure,
    toolkit,
    limits = {},
    store = KeyValueStore.layerMemory,
    handle: restored,
} = {}) {
    const [pushes, watches, pending, handle, folder] = yield* Effect.all([
        Queue.unbounded<typeof AutomationRpcs.Event.Type>(),
        SubscriptionRef.make<readonly Parameters<AutomationClient['Service']['watch']>[0][]>([]),
        Queue.unbounded<Effect.Effect<void, never, Handle | ToolServices>>(),
        Ref.make(Option.fromUndefinedOr(restored)),
        existing === undefined ? FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped()) : Effect.succeed(existing),
    ]);

    // --- [APPLICATION]

    const requests = AutomationRpcs.toLayer({
        installations: failUnexpected,
        installation: failUnexpected,
        pasteboard: failUnexpected,
        query: failUnexpected,
        intern: failUnexpected,
        installationsOpening: failUnexpected,
        act: failUnexpected,
        activate: failUnexpected,
        quit: failUnexpected,
        dictionary: failUnexpected,
        execute: failUnexpected,
        capture: failUnexpected,
        screen: failUnexpected,
        scale: failUnexpected,
        diagnostics: failUnexpected,
        launch: () => Stream.die(new Error('unexpected launch')),
        watch: (request) => SubscriptionRef.update(watches, Array.append(request)).pipe(Effect.as(Instance.Watched.make(Struct.assign(instance, { instance: request.instance })))),
        release: () => Effect.void,
        interface: ({ scope }) => read(scope),
        subscribe: () => Stream.fromQueue(pushes).pipe(Stream.mapEffect((event) => Effect.orDie(encodeEvent(event)))),
        ...answers,
    });

    const { Event } = AutomationRpcs;
    yield* Queue.offerAll(pushes, [...Array.fromNullishOr(session).map((value) => Event.cases.session.make({ read: Result.succeed(value) })), Event.cases.installations.make({ installations: installed, unreadable: [] }), Event.cases.instances.make({ read: Result.succeed(running) })]);
    const context = yield* Layer.build(Layer.mergeAll(ApplicationCatalog.layer(), InterfaceMaps.layer({ folder }), Layer.mock(DarwinHost, { pressure })).pipe(Layer.provideMerge(AutomationClient.layerHandlers), Layer.provide(requests)));
    const application = updateClient === undefined ? context : Context.add(context, AutomationClient, updateClient(Context.get(context, AutomationClient)));
    const { instances, events } = Context.get(application, AutomationClient);
    const { use } = Context.get(application, InterfaceMaps);
    yield* map === undefined ? Effect.void : use(instance, ({ update }) => update(() => Effect.succeed(map)));

    // --- [SERVER]

    const probe = Server.toolkit(Probe).pipe(
        Layer.provide(
            Probe.toLayer(
                Effect.map(Effect.context<ToolServices>(), (services) => ({
                    probe: () =>
                        Effect.flatten(Queue.take(pending)).pipe(
                            Effect.updateContext((request: Context.Context<Handle>) => Context.merge(services, request)),
                            Effect.as({ complete: true }),
                        ),
                })),
            ),
        ),
    );

    const tools = AutomationToolkit.layerNoDeps(toolkit).pipe(Layer.provide(Layer.succeed(AutomationTools.Limits, { ...AutomationTools.Limits.defaultValue(), ...limits })));
    const registrations = probe.pipe(Layer.provideMerge(tools), Layer.provideMerge(Layer.succeedContext(application)));
    const client = yield* McpTest.makeClient(Server.layer({ name: 'automation', version: '1.0.0', registrations, store }).pipe(Layer.provide([layerAead, layerSecureRandom]), Layer.orDie), { protocols: [McpProtocol.v2025_11_25] });

    const call = Effect.fnUntraced(function* (name: string, parameters: Readonly<Record<string, Schema.Json>> = {}, sessionHandle: typeof handle = handle) {
        const { content, isError, structuredContent } = yield* client.callTool({ name, arguments: { ...parameters, ...Option.getOrUndefined(Option.bindTo(yield* Ref.get(sessionHandle), 'handle')) } });
        const text = content.flatMap((block) => (block.type === 'text' ? [block.text] : [])).join('\n');
        const refusal = decodeRefusal(text);
        const { handle: issued, notices, ...value } = isError === true ? { notices: [], ...Option.getOrUndefined(refusal) } : yield* decodeAnswer(structuredContent);
        yield* Ref.update(sessionHandle, (prior) => Option.orElse(Option.fromUndefinedOr(issued), () => prior));
        return isError === true ? yield* new Cause.UnknownError(content, Option.match(refusal, { onNone: () => text, onSome: ({ failure }) => failure })) : { value, notices, content, handle: yield* Effect.flatMap(Ref.get(sessionHandle), Effect.fromOption) };
    });

    const run = Effect.fnUntraced(function* <A, E>(task: Effect.Effect<A, E, Handle | ToolServices>, sessionHandle: typeof handle = handle) {
        const done = yield* Deferred.make<Exit.Exit<A, E>>();
        yield* Queue.offer(
            pending,
            task.pipe(
                Effect.exit,
                Effect.flatMap((exit) => Deferred.succeed(done, exit)),
                Effect.asVoid,
            ),
        );
        const { notices } = yield* call('probe', {}, sessionHandle);
        return { value: yield* Effect.flatten(Deferred.await(done)), notices };
    });

    return {
        call,
        run,
        client,
        watches,
        list: Effect.fnUntraced(function* (rows: readonly Instance[]) {
            const applied = yield* instances.changes.pipe(Stream.drop(1), Stream.runHead, Effect.forkChild({ startImmediately: true }));
            yield* Queue.offer(pushes, Event.cases.instances.make({ read: Result.succeed(rows) }));
            yield* Fiber.join(applied);
        }),
        refuse: Effect.fnUntraced(function* (failure: AutomationError) {
            const elsewhere = InstanceEvent.make({ instance: Instance.fields.instance.make('1@1'), sequence: 1, at: DateTime.makeUnsafe(0), change: { _tag: 'hidden', hidden: false } });
            const applied = yield* events.pipe(
                Stream.filter(({ event }) => event.instance === elsewhere.instance),
                Stream.runHead,
                Effect.forkChild({ startImmediately: true }),
            );
            yield* Queue.offerAll(pushes, [Event.cases.instances.make({ read: Result.fail(failure) }), Event.cases.changed.make({ referenceScope: instance.referenceScope, read: Result.succeed(elsewhere) })]);
            yield* Fiber.join(applied);
        }),
        publish: (event: InstanceEvent, referenceScope: string = instance.referenceScope) => Effect.asVoid(Queue.offer(pushes, Event.cases.changed.make({ referenceScope, read: Result.succeed(event) }))),
        folder,
    };
}, Effect.provide(layer));

const FakeApplication = {
    frame: { png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true } satisfies typeof Capture.Image.Type,
    installation,
    instance,
    window,
    container: (ref: number, locator: string, options: { readonly title: string; readonly children: readonly InterfaceElement[] } & Partial<typeof InterfaceElement.cases.container.Type>) => InterfaceElement.cases.container.make({ ref, locator, kind: 'window', ...options }),
    control: (ref: number, locator: string, { text, ...options }: { readonly text: string } & Partial<typeof InterfaceElement.cases.control.Type>) => InterfaceElement.cases.control.make({ ref, locator, label: { text }, kind: 'action', ...options }),
    entry: (title: string, controls: Readonly<Record<string, unknown>>, { openers = [], ...fields }: { readonly openers?: readonly { readonly container: string; readonly control: string }[]; readonly lastBuild?: string } = {}) =>
        decodeEntry({ container: { title, kind: 'window', modal: false, readings: [], stats: stats(fields), openers: openers.map((opener) => ({ ...opener, stats: stats(fields) })) }, controls }),
    open,
    storedControl: (text: string, fields?: Parameters<typeof stats>[0]) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(fields) }),
    target: <A, E, R>(use: (selected: ApplicationInterface) => Effect.Effect<A, E, R>): Effect.Effect<A, E | Error, R | Handle | Target> =>
        Effect.flatMap(
            Target.use(({ set }) => set(installation, instance.instance)),
            use,
        ),
    withSupervisor: <Y extends Effect.Effect<unknown, object, Scope.Scope>>(task: (settle: Effect.Effect<void>) => Generator<Y, void, never>) => Effect.flatMap(FiberDiagnostics.make(), (diagnostics) => Effect.gen(() => task(FiberDiagnostics.settle(diagnostics))).pipe(Effect.scoped, Effect.withSupervisor(diagnostics))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeApplication };
