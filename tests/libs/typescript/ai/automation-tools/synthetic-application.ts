import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { ApplicationInterface } from '@rasm/automation-tools/handle/application-interface';
import { notices } from '@rasm/automation-tools/handle/notices';
import { ShownImages } from '@rasm/automation-tools/handle/shown-images';
import { Target } from '@rasm/automation-tools/target';
import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap, InterfaceMapEntry } from '@rasm/macos-automation/interface/map.node';
import type { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Cli } from '@rasm/mcp/cli.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle, ServerHandleStore } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Duration, Effect, type Exit, FiberDiagnostics, FileSystem, Layer, Option, Path, PubSub, Queue, Ref, Result, Schema, type Scope, Stream, SubscriptionRef } from 'effect';
import { McpProtocol, type McpSchema, type McpServer, McpTest, Tool, Toolkit } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import { Jwk } from 'effect/jose';
import { RpcTest, type Rpc, type RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

const Probe = Toolkit.make(Tool.make('probe', { description: 'Observes a synthetic application', parameters: Tool.EmptyParams, success: Schema.Struct({ complete: Schema.Boolean }), dependencies: [ServerHandle] }));
const Completed = Schema.Struct({ handle: Schema.optionalKey(Schema.String), complete: Schema.Literal(true) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownSync(InterfaceMapEntry);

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
const frame: typeof Capture.Frame.Type = Capture.Frame.make({ png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true });
const target = new ApplicationInterface({ row: installation, live: instance });
const stats = ({ first = '2026-01-01T00:00:00Z', ...stated }: { readonly first?: string; readonly verified?: string } = {}) => ({ seen: 1, missed: 0, first, last: first, revision: first, persistent: true, unexplained: [], ...stated });
const remembered = (text: string, stated?: Parameters<typeof stats>[0]) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(stated) });
const unexpected = () => Effect.die(new Error('unexpected host call'));
const SyntheticApplication: {
    readonly installation: typeof installation;
    readonly instance: typeof instance;
    readonly window: typeof window;
    readonly frame: typeof frame;
    readonly target: typeof target;
    readonly remembered: typeof remembered;
    readonly entry: (title: string, controls: Readonly<Record<string, unknown>>, options?: { readonly openers?: readonly { readonly container: string; readonly control: string }[]; readonly verified?: string }) => InterfaceMapEntry;
    readonly supervised: <E, R>(task: (settle: Effect.Effect<void>) => Effect.Effect<void, E, R>) => Effect.Effect<void, E, Exclude<R, Scope.Scope>>;
    readonly container: (ref: number, locator: string, options: { readonly title: string; readonly children: readonly Element[] } & Partial<typeof Element.cases.container.Type>) => typeof Element.cases.container.Type;
    readonly control: (ref: number, locator: string, options: { readonly text: string } & Partial<typeof Element.cases.control.Type>) => typeof Element.cases.control.Type;
    readonly open: (options?: {
        readonly map?: InterfaceMap;
        readonly read?: (scope: typeof InterfaceTree.Scope.Type) => Effect.Effect<InterfaceTree, AutomationError>;
        readonly client?: { readonly [R in Exclude<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' | 'subscribe' }> as R['_tag']]?: (payload: Rpc.Payload<R>) => Effect.Effect<Rpc.Success<R>, Rpc.Error<R>> };
        readonly catalog?: Partial<ApplicationCatalog['Service']>;
        readonly launch?: AutomationClient['Service']['launch'];
        readonly restored?: { readonly handle: string; readonly body: typeof ServerHandleStore.Record.Type };
        readonly install?: Layer.Layer<never, Error, AutomationClient | ApplicationCatalog | Host | Cli | Path.Path | FileSystem.FileSystem | Context.Service.Identifier<typeof ShownImages.LongestSide> | Server | McpServer.McpServer | McpServer.McpRequest.From<'Requires', ServerHandle>>;
    }) => Effect.Effect<
        {
            readonly run: <A, E>(
                task: Effect.Effect<A, E, Server | ServerHandle | Layer.Success<typeof Target.layer> | AutomationClient | ApplicationCatalog | InterfaceMap | Host | Cli | Path.Path | Context.Service.Identifier<typeof ShownImages.LongestSide> | SecureRandom.SecureRandom>,
            ) => Effect.Effect<{ readonly value: A; readonly result: McpSchema.CallToolResult }, E | Error | McpSchema.McpErrorBase>;
            readonly client: McpTest.Client;
            readonly running: SubscriptionRef.SubscriptionRef<readonly Instance[]>;
            readonly events: PubSub.PubSub<InstanceEvent>;
            readonly watches: SubscriptionRef.SubscriptionRef<readonly Parameters<AutomationClient['Service']['watch']>[0][]>;
            readonly states: Server['Service']['states'];
        },
        Error,
        Scope.Scope
    >;
} = {
    installation,
    instance,
    window,
    frame,
    target,
    remembered,
    entry: (title, controls, { openers = [], ...stated } = {}) => decodeEntry({ container: { title, kind: 'window', modal: false, scopes: [], stats: stats(stated), openers: openers.map((opener) => ({ ...opener, stats: stats(stated) })) }, controls }),
    supervised: (task) => Effect.flatMap(FiberDiagnostics.make(), (diagnostics) => task(FiberDiagnostics.settle(diagnostics)).pipe(Effect.scoped, Effect.withSupervisor(diagnostics))),
    container: (ref, locator, options) => Element.cases.container.make({ ref, locator, kind: 'window', ...options }),
    control: (ref, locator, { text, ...options }) => Element.cases.control.make({ ref, locator, label: { text }, kind: 'action', ...options }),
    open: Effect.fnUntraced(function* ({ map = InterfaceMap.empty, read = () => Effect.succeed({ sequence: 0, elements: [] }), client = {}, catalog: overrides = {}, launch = unexpected, restored, install } = {}) {
        const [running, events, watches, stored] = yield* Effect.all([SubscriptionRef.make<readonly Instance[]>([instance]), PubSub.unbounded<InstanceEvent>(), SubscriptionRef.make<readonly Parameters<AutomationClient['Service']['watch']>[0][]>([]), Ref.make(map)]);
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
            launch: () => Stream.die(new Error('unexpected launch')),
            act: unexpected,
            activate: unexpected,
            quit: unexpected,
            dictionary: unexpected,
            execute: unexpected,
            capture: unexpected,
            screen: unexpected,
            scale: unexpected,
            diagnostics: unexpected,
            subscribe: () => Stream.die(new Error('unexpected host subscription')),
            ...client,
        });
        const rpc = yield* RpcTest.makeClient(AutomationRpcs).pipe(Effect.provide(handlers));
        const automation = AutomationClient.of({
            ...rpc,
            launch,
            running,
            changes: Stream.fromPubSub(events),
            observations: Stream.empty,
            session: Effect.succeedNone,
            connected: Stream.succeed(1),
            ended: Effect.never,
            installed: yield* SubscriptionRef.make<typeof Installation.Listing.Type>({ installations: [installation], unreadable: [] }),
        });
        const entries = Effect.succeed([installation]);
        const catalog = ApplicationCatalog.of({ entries, byBundle: Effect.succeed({ [installation.url.href]: installation }), changes: Stream.succeed([installation]), find: () => Effect.succeed(installation), resolve: () => Effect.succeed(installation), ...overrides });
        const maps = InterfaceMap.Store.of({
            read: () => Ref.get(stored).pipe(Effect.map((held) => ({ en: held }))),
            use: (_, use) =>
                use({
                    present: Ref.get(stored),
                    observe: unexpected,
                    learn: (described) => Ref.modify(stored, (held) => held.learn(described)),
                    prove: (proofs) => Ref.update(stored, (held) => proofs.reduce((next, proof) => next.prove(proof), held)).pipe(Effect.as(undefined)),
                    observePointer: (pointer) => Ref.update(stored, (held) => held.observePointer(pointer)).pipe(Effect.as(undefined)),
                }),
        });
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
            Context.add(InterfaceMap.Store, maps),
            Context.add(Host, host),
            Context.add(Path.Path, path),
            Context.add(SecureRandom.SecureRandom, random),
            Context.add(ShownImages.LongestSide, 640),
            Context.add(Cli, { logs: '/synthetic/logs', state, cache: (owner, kind) => `${owner}/${kind}`, user: { username: 'artist', homedir: '/Users/artist' } }),
        );
        const pending = yield* Queue.unbounded<Effect.Effect<void, never, ServerHandle | Server | Layer.Success<typeof Target.layer>>>();
        const handler = Effect.gen(function* () {
            yield* Effect.flatten(Queue.take(pending));
            return { complete: true };
        });
        const service = yield* Deferred.make<Server['Service']>();
        const registration = Layer.unwrap(
            Effect.all([Server, Effect.context<Server | Layer.Success<typeof Target.layer>>()]).pipe(
                Effect.tap(([server]) => Deferred.succeed(service, server)),
                Effect.map(([, built]) => Layer.effectDiscard(ToolCall.register(Probe)).pipe(Layer.provide(Probe.toLayer({ probe: () => Effect.updateContext(handler, (request) => Context.merge(built, request)) })))),
            ),
        );
        const app =
            install === undefined
                ? Layer.merge(registration, notices).pipe(Layer.provide(Target.layer), Layer.provide(Layer.succeedContext(services)))
                : Layer.merge(Server.use((server) => Deferred.succeed(service, server)).pipe(Layer.effectDiscard), install).pipe(Layer.provide([Layer.succeedContext(services), layer]));
        const scheme = yield* Server.scheme('test-automation');
        const persisted = Layer.effect(ServerHandleStore, Jwk.generateSecret('dir').pipe(Effect.map((secret) => ServerHandleStore.of({ open: () => Effect.succeed({ secret, sequence: 0, entries: restored === undefined ? [] : [restored], sync: () => Effect.void }) })))).pipe(
            Layer.provide([layerAead, layerSecureRandom]),
        );
        const connected = yield* McpTest.makeClient(
            Server.make({ retention: Duration.minutes(5), limit: 64, within: Duration.minutes(1), implementation: { name: scheme, version: '1.0.0' } }).pipe(
                Effect.flatMap((server) => server.install(app)),
                Layer.effectDiscard,
                Layer.provide([layerAead, layerSecureRandom, persisted]),
                Layer.orDie,
            ),
            { protocols: [McpProtocol.v2025_11_25] },
        );
        const handle = yield* Ref.make<string | undefined>(restored?.handle);
        const run = Effect.fnUntraced(function* <A, E>(task: Effect.Effect<A, E, Server | ServerHandle | Layer.Success<typeof Target.layer> | AutomationClient | ApplicationCatalog | InterfaceMap | Host | Cli | Path.Path | Context.Service.Identifier<typeof ShownImages.LongestSide> | SecureRandom.SecureRandom>) {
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
        return { run, client: connected, running, events, watches, states: (yield* Deferred.await(service)).states };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SyntheticApplication };
