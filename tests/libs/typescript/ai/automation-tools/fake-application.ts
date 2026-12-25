import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { notices } from '@rasm/automation-tools/notices';
import { ShownImages } from '@rasm/automation-tools/shown-images';
import { Target } from '@rasm/automation-tools/target';
import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Cli } from '@rasm/mcp/cli.node';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Duration, Effect, type Exit, Fiber, FiberDiagnostics, FileSystem, Layer, Option, Path, Queue, Ref, Result, Schema, type Scope, Stream, SubscriptionRef } from 'effect';
import { McpProtocol, type McpSchema, type McpServer, McpTest, Tool, Toolkit } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { KeyValueStore } from 'effect/persistence';
import type { Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

const Probe = Toolkit.make(Tool.make('probe', { description: 'Observes a fake application', parameters: Tool.EmptyParams, success: Schema.Struct({ complete: Schema.Boolean }), dependencies: [Handle] }));
const Completed = Schema.Struct({ handle: Schema.optionalKey(Schema.String), complete: Schema.Literal(true) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const decodeEntry = Schema.decodeUnknownSync(InterfaceMap.Entry);

// --- [FIXTURES] ------------------------------------------------------------------------

const bundle = new URL('file:///Applications/Sketchbook.app/');
const installation = ApplicationCatalog.Application.make({ url: bundle, identifier: 'test.sketchbook', name: 'Sketchbook', product: 'Sketchbook', channel: Option.none(), drivenBy: Option.none(), activationPolicy: 'regular' });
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
    state: Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [window] }),
    listeningPorts: Result.succeed([]),
});
const frame: typeof Capture.Image.Type = Capture.Image.make({ png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true });
const target = new ApplicationInterface({ row: installation, live: instance });
const stats = ({ first = '2026-01-01T00:00:00Z', ...stated }: { readonly first?: string; readonly lastBuild?: string } = {}) => ({ seen: 1, missed: 0, first, last: first, lastOpened: first, persistent: true, unexplained: [], ...stated });
const remembered = (text: string, stated?: Parameters<typeof stats>[0]) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(stated) });
const unexpected = () => Effect.die(new Error('unexpected host call'));
const FakeApplication: {
    readonly installation: typeof installation;
    readonly instance: typeof instance;
    readonly window: typeof window;
    readonly frame: typeof frame;
    readonly target: typeof target;
    readonly remembered: typeof remembered;
    readonly entry: (title: string, controls: Readonly<Record<string, unknown>>, options?: { readonly openers?: readonly { readonly container: string; readonly control: string }[]; readonly lastBuild?: string }) => InterfaceMap['containers'][string];
    readonly supervised: <E, R>(task: (settle: Effect.Effect<void>) => Effect.Effect<void, E, R>) => Effect.Effect<void, E, Exclude<R, Scope.Scope>>;
    readonly container: (ref: number, locator: string, options: { readonly title: string; readonly children: readonly InterfaceElement[] } & Partial<typeof InterfaceElement.cases.container.Type>) => typeof InterfaceElement.cases.container.Type;
    readonly control: (ref: number, locator: string, options: { readonly text: string } & Partial<typeof InterfaceElement.cases.control.Type>) => typeof InterfaceElement.cases.control.Type;
    readonly open: (options?: {
        readonly map?: InterfaceMap;
        readonly read?: (scope: typeof InterfaceTree.Scope.Type) => Effect.Effect<InterfaceTree, AutomationError>;
        readonly client?: { readonly [R in Exclude<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' | 'subscribe' }> as R['_tag']]?: (payload: Rpc.Payload<R>) => Effect.Effect<Rpc.Success<R>, Rpc.Error<R>> };
        readonly catalog?: Partial<ApplicationCatalog['Service']>;
        readonly launch?: (payload: Rpc.Payload<Extract<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' }>>) => Stream.Stream<typeof AutomationRpcs.LaunchEvent.Type>;
        readonly restored?: { readonly handle: string; readonly store: Layer.Layer<KeyValueStore.KeyValueStore> };
        readonly store?: Layer.Layer<KeyValueStore.KeyValueStore>;
        readonly install?: Layer.Layer<never, Error, AutomationClient | ApplicationCatalog | Host | Cli | Path.Path | FileSystem.FileSystem | Context.Service.Identifier<typeof ShownImages.LongestSide> | Server | McpServer.McpServer | McpServer.McpRequest.From<'Requires', Handle>>;
    }) => Effect.Effect<
        {
            readonly run: <A, E>(
                task: Effect.Effect<A, E, Server | Handle | Layer.Success<typeof Target.layer> | AutomationClient | ApplicationCatalog | InterfaceMaps | Host | Cli | Path.Path | Context.Service.Identifier<typeof ShownImages.LongestSide> | SecureRandom.SecureRandom>,
            ) => Effect.Effect<{ readonly value: A; readonly result: McpSchema.CallToolResult }, E | Error | McpSchema.McpErrorBase>;
            readonly client: McpTest.Client;
            readonly list: (rows: readonly Instance[]) => Effect.Effect<void>;
            readonly publish: (event: InstanceEvent) => Effect.Effect<void>;
            readonly watches: SubscriptionRef.SubscriptionRef<readonly Parameters<AutomationClient['Service']['watch']>[0][]>;
            readonly states: Server['Service']['states'];
            readonly handle: Effect.Effect<string, Error>;
        },
        Error,
        Scope.Scope
    >;
    readonly targetedBefore: (id: Instance['instance']) => Effect.Effect<{ readonly handle: string; readonly store: Layer.Layer<KeyValueStore.KeyValueStore> }, Error | McpSchema.McpErrorBase, Scope.Scope>;
} = {
    installation,
    instance,
    window,
    frame,
    target,
    remembered,
    entry: (title, controls, { openers = [], ...stated } = {}) => decodeEntry({ container: { title, kind: 'window', modal: false, readings: [], stats: stats(stated), openers: openers.map((opener) => ({ ...opener, stats: stats(stated) })) }, controls }),
    supervised: (task) => Effect.flatMap(FiberDiagnostics.make(), (diagnostics) => task(FiberDiagnostics.settle(diagnostics)).pipe(Effect.scoped, Effect.withSupervisor(diagnostics))),
    container: (ref, locator, options) => InterfaceElement.cases.container.make({ ref, locator, kind: 'window', ...options }),
    control: (ref, locator, { text, ...options }) => InterfaceElement.cases.control.make({ ref, locator, label: { text }, kind: 'action', ...options }),
    open: Effect.fnUntraced(function* ({ map = InterfaceMap.empty, read = () => Effect.succeed({ sequence: 0, elements: [] }), client = {}, catalog: overrides = {}, launch = () => Stream.die(new Error('unexpected launch')), restored, store = restored?.store, install } = {}) {
        const [pushes, watches, stored] = yield* Effect.all([Queue.unbounded<typeof AutomationRpcs.Event.Type>(), SubscriptionRef.make<readonly Parameters<AutomationClient['Service']['watch']>[0][]>([]), Ref.make(map)]);
        const handlers = AutomationRpcs.toLayer({
            installations: unexpected,
            installation: unexpected,
            pasteboard: unexpected,
            watch: (request) => SubscriptionRef.update(watches, Array.append(request)).pipe(Effect.as(instance)),
            release: () => Effect.void,
            interface: ({ scope }) => read(scope),
            query: unexpected,
            actions: unexpected,
            intern: unexpected,
            installationsOpening: unexpected,
            launch,
            act: unexpected,
            activate: unexpected,
            quit: unexpected,
            dictionary: unexpected,
            execute: unexpected,
            capture: unexpected,
            screen: unexpected,
            scale: unexpected,
            diagnostics: unexpected,
            subscribe: () => Stream.fromQueue(pushes).pipe(Stream.mapEffect((event) => Effect.orDie(encodeEvent(event)))),
            ...client,
        });
        yield* Queue.offerAll(pushes, [AutomationRpcs.Event.cases.installations.make({ installations: [installation], unreadable: [] }), AutomationRpcs.Event.cases.instances.make({ read: Result.succeed([instance]) })]);
        const automation = Context.get(yield* Layer.build(AutomationClient.layerHandlers.pipe(Layer.provide(handlers))), AutomationClient);
        const list = Effect.fnUntraced(function* (rows: readonly Instance[]) {
            const applied = yield* automation.instances.changes.pipe(Stream.drop(1), Stream.runHead, Effect.forkChild({ startImmediately: true }));
            yield* Queue.offer(pushes, AutomationRpcs.Event.cases.instances.make({ read: Result.succeed(rows) }));
            yield* Fiber.join(applied);
        });
        const entries = Effect.succeed([installation]);
        const catalog = ApplicationCatalog.of({ entries, byBundle: Effect.succeed({ [installation.url.href]: installation }), changes: Stream.succeed([installation]), find: () => Effect.succeed(installation), findUnclaimed: () => Effect.succeed(installation), owner: () => Effect.succeedNone, ...overrides });
        const maps = InterfaceMaps.of({ read: () => Ref.get(stored).pipe(Effect.map((held) => ({ en: held }))), use: (_, use) => use({ present: Ref.get(stored), modify: (step) => Ref.modify(stored, step), update: (step) => Ref.update(stored, step).pipe(Effect.as(undefined)) }) });
        const host = Host.of({
            memory: Effect.die('unrequested memory'),
            thermal: Effect.die('unrequested thermal'),
            advisory: Effect.die('unrequested advisory'),
            lowPowerMode: Effect.die('unrequested power mode'),
            power: Effect.die('unrequested power'),
            pressure: Effect.succeed({ memory: { pressure: 'DISPATCH_MEMORYPRESSURE_NORMAL', freePercentage: 61 }, thermal: 'kOSThermalPressureLevelNominal', advisory: {}, lowPowerMode: false }),
            state: Effect.die('unrequested host state'),
            pressureChanges: Stream.empty,
            changes: Stream.empty,
        });
        const [path, random] = yield* Effect.all([Effect.provide(Path.Path, Path.layer), Effect.provide(SecureRandom.SecureRandom, layerSecureRandom)]);
        const state = install === undefined ? '/synthetic/state' : yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()).pipe(Effect.provide(layer));
        const services = Context.make(AutomationClient, automation).pipe(
            Context.add(ApplicationCatalog, catalog),
            Context.add(InterfaceMaps, maps),
            Context.add(Host, host),
            Context.add(Path.Path, path),
            Context.add(SecureRandom.SecureRandom, random),
            Context.add(ShownImages.LongestSide, 640),
            Context.add(Cli, { identifier: 'test.automation', logs: '/synthetic/logs', state, cache: (owner, kind) => `${owner}/${kind}` }),
        );
        const pending = yield* Queue.unbounded<Effect.Effect<void, never, Handle | Server | Layer.Success<typeof Target.layer>>>();
        const handler = Effect.gen(function* () {
            yield* Effect.flatten(Queue.take(pending));
            return { complete: true };
        });
        const service = yield* Deferred.make<Server['Service']>();
        const registration = Layer.unwrap(
            Effect.all([Server, Effect.context<Server | Layer.Success<typeof Target.layer>>()]).pipe(
                Effect.tap(([server]) => Deferred.succeed(service, server)),
                Effect.map(([, built]) => Server.toolkit(Probe).pipe(Layer.provide(Probe.toLayer({ probe: () => Effect.updateContext(handler, (request) => Context.merge(built, request)) })))),
            ),
        );
        const app =
            install === undefined
                ? Layer.merge(registration, notices).pipe(Layer.provide(Target.layer), Layer.provide(Layer.succeedContext(services)))
                : Layer.merge(Server.use((server) => Deferred.succeed(service, server)).pipe(Layer.effectDiscard), install).pipe(Layer.provide([Layer.succeedContext(services), layer]));
        const server = Server.layer({ name: 'test-automation', version: '1.0.0', retention: Duration.minutes(5), notices: 64, answerWithin: Duration.minutes(1), registrations: app, store });
        const connected = yield* McpTest.makeClient(server.pipe(Layer.provide([layerAead, layerSecureRandom]), Layer.orDie), { protocols: [McpProtocol.v2025_11_25] });
        const handle = yield* Ref.make<string | undefined>(restored?.handle);
        const run = Effect.fnUntraced(function* <A, E>(task: Effect.Effect<A, E, Server | Handle | Layer.Success<typeof Target.layer> | AutomationClient | ApplicationCatalog | InterfaceMaps | Host | Cli | Path.Path | Context.Service.Identifier<typeof ShownImages.LongestSide> | SecureRandom.SecureRandom>) {
            const done = yield* Deferred.make<Exit.Exit<A, E>>();
            const action = task.pipe(
                Effect.provideContext(services),
                Effect.exit,
                Effect.tap((result) => Deferred.succeed(done, result)),
                Effect.asVoid,
            );
            yield* Queue.offer(pending, action);
            const prior = yield* Ref.get(handle);
            const result = yield* connected.callTool({ name: 'probe', arguments: prior === undefined ? {} : { handle: prior } });
            const completed = yield* Schema.decodeUnknownEffect(Completed)(result.structuredContent).pipe(Effect.mapError((error) => new Cause.UnknownError(result, error.message)));
            yield* Ref.set(handle, yield* Effect.fromNullishOr(completed.handle ?? prior));
            return { value: yield* Deferred.await(done).pipe(Effect.flatten), result };
        });
        return { run, client: connected, list, publish: (event) => Queue.offer(pushes, AutomationRpcs.Event.cases.changed.make({ read: Result.succeed(event) })).pipe(Effect.asVoid), watches, states: (yield* Deferred.await(service)).states, handle: Effect.flatMap(Ref.get(handle), Effect.fromNullishOr) };
    }),
    targetedBefore: Effect.fnUntraced(function* (id) {
        const store = Layer.succeedContext(yield* Layer.build(KeyValueStore.layerMemory));
        const handle = yield* Effect.scoped(
            Effect.gen(function* () {
                const { run, handle: issued } = yield* FakeApplication.open({ store });
                yield* run(Target.set({ row: installation, instance: id }));
                return yield* issued;
            }),
        );
        return { handle, store };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeApplication };
