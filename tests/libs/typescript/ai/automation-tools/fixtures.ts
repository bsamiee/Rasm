import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Notices } from '@rasm/automation-tools/handle/notices';
import { View } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Host } from '@rasm/darwin/host';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Event } from '@rasm/macos-automation/application/event';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import type { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Cli } from '@rasm/mcp/cli.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Duration, Effect, type Exit, HashMap, Layer, Option, Path, PubSub, Queue, Ref, Result, Schema, type Scope, Stream, SubscriptionRef } from 'effect';
import { McpProtocol, type McpSchema, McpTest, Tool, Toolkit } from 'effect/ai';
import { Jwk } from 'effect/jose';
import { RpcTest, type Rpc, type RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type Handle = Context.Service.Identifier<typeof Server.Handle>;
type Services = Server | Handle | AutomationClient | ApplicationCatalog | InterfaceMap | Host | Cli | Path.Path | Context.Service.Identifier<typeof View.Side>;
type Client = AutomationClient['Service'];
interface FixtureOptions {
    readonly map?: InterfaceMap;
    readonly read?: (scope: typeof Element.ReadScope.Type) => Effect.Effect<typeof Element.InterfaceTree.Type, AutomationError>;
    readonly client?: { readonly [R in Exclude<RpcGroup.Rpcs<typeof AutomationClient.Rpcs>, { readonly _tag: 'launch' | 'subscribe' }> as R['_tag']]?: (payload: Rpc.Payload<R>) => Effect.Effect<Rpc.Success<R>, Rpc.Error<R>> };
    readonly catalog?: Partial<ApplicationCatalog['Service']>;
    readonly launch?: Client['launch'];
    readonly restored?: { readonly handle: string; readonly body: typeof Server.HandleStore.Record.Type };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const bundle = new URL('file:///Applications/Sketchbook.app');
const row = ApplicationCatalog.Application.make({ url: bundle, identifier: 'test.sketchbook', name: 'Sketchbook', product: 'Sketchbook', channel: Option.none(), drivenBy: Option.none(), activationPolicy: 'regular' });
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
const live = Instance.Watched.make({ instance: Instance.fields.instance.make('123@456'), identifier: row.identifier, name: row.name, url: bundle, language: 'en', state: Instance.State.cases.running.make({ active: true, status: { _tag: 'responding' }, windows: [window] }), listeningPorts: Result.succeed([]) });
const Probe = Toolkit.make(Tool.make('probe', { description: 'Observes a synthetic application', parameters: Tool.EmptyParams, success: Schema.Struct({ complete: Schema.Boolean }), dependencies: [Server.Handle] }));
const Completed = Schema.Struct({ handle: Schema.optionalKey(Schema.String), complete: Schema.Literal(true) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tree = (sequence: number, elements: readonly Element[]) => ({ sequence, elements });

const unexpected = () => Effect.die(new Error('unexpected host call'));

const fixture: (
    options?: FixtureOptions,
) => Effect.Effect<
    {
        readonly run: <A, E>(task: Effect.Effect<A, E, Services>) => Effect.Effect<{ readonly value: A; readonly result: McpSchema.CallToolResult }, E | Error | McpSchema.McpErrorBase>;
        readonly running: SubscriptionRef.SubscriptionRef<readonly Instance[]>;
        readonly events: PubSub.PubSub<typeof Event.InstanceEvent.Type>;
        readonly watches: SubscriptionRef.SubscriptionRef<readonly Parameters<Client['watch']>[0][]>;
        readonly states: Server['Service']['states'];
    },
    Error,
    Scope.Scope
> = Effect.fnUntraced(function* ({ map = InterfaceMap.empty, read = () => Effect.succeed(tree(0, [])), client = {}, catalog: overrides = {}, launch = unexpected, restored }: FixtureOptions = {}) {
    const [running, events, watches, stored] = yield* Effect.all([SubscriptionRef.make<readonly Instance[]>([live]), PubSub.unbounded<typeof Event.InstanceEvent.Type>(), SubscriptionRef.make<readonly Parameters<Client['watch']>[0][]>([]), Ref.make(map)]);
    const handlers = AutomationClient.Rpcs.toLayer({
        installations: unexpected,
        installation: unexpected,
        pasteboard: unexpected,
        watch: (request) => SubscriptionRef.update(watches, Array.append(request)).pipe(Effect.as(live)),
        release: () => Effect.void,
        interface: ({ scope }: Rpc.Payload<Extract<RpcGroup.Rpcs<typeof AutomationClient.Rpcs>, { readonly _tag: 'interface' }>>) => read(scope),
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
    const rpc = yield* RpcTest.makeClient(AutomationClient.Rpcs).pipe(Effect.provide(handlers));
    const automation = AutomationClient.of({
        ...rpc,
        launch,
        running,
        changes: Stream.fromPubSub(events),
        observations: Stream.empty,
        session: Effect.succeedNone,
        connected: Stream.succeed(1),
        ended: Effect.never,
        installed: yield* SubscriptionRef.make<typeof Installation.Listing.Type>({ installations: [row], unreadable: [] }),
    });
    const entries = Effect.succeed([row]);
    const catalog = ApplicationCatalog.of({ entries, byBundle: Effect.succeed({ [row.url.href]: row }), changes: Stream.succeed([row]), find: () => Effect.succeed(row), resolve: () => Effect.succeed(row), ...overrides });
    const maps = InterfaceMap.Store.of({
        read: () => Ref.get(stored).pipe(Effect.map((held) => ({ en: held }))),
        use: (_, use) =>
            use({
                present: Ref.get(stored),
                observe: unexpected,
                learn: () => unexpected(),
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
    const path = yield* Effect.provide(Path.Path, Path.layer);
    const services = Context.make(AutomationClient, automation).pipe(
        Context.add(ApplicationCatalog, catalog),
        Context.add(InterfaceMap.Store, maps),
        Context.add(Host, host),
        Context.add(Path.Path, path),
        Context.add(View.Side, 640),
        Context.add(Cli, { logs: '/synthetic/logs', state: '/synthetic/state', cache: (owner, kind) => `${owner}/${kind}` }),
    );
    const pending = yield* Queue.unbounded<Effect.Effect<void, never, Handle | Server>>();
    const handler = Effect.gen(function* () {
        yield* Effect.flatten(Queue.take(pending));
        return { complete: true };
    });
    const service = yield* Deferred.make<Server['Service']>();
    const registration = Layer.unwrap(
        Server.pipe(
            Effect.tap((server) => Deferred.succeed(service, server)),
            Effect.map((server) => Layer.effectDiscard(ToolCall.register(Probe)).pipe(Layer.provide(Probe.toLayer({ probe: () => handler.pipe(Effect.provideService(Server, server)) })))),
        ),
    );
    const app = Layer.merge(registration, Notices.layer).pipe(Layer.provide(Target.layer), Layer.provide(Layer.succeedContext(services)));
    const scheme = yield* Server.scheme('test-automation');
    const persisted = Layer.effect(Server.HandleStore, Jwk.generateSecret('dir').pipe(Effect.map((secret) => Server.HandleStore.of({ open: () => Effect.succeed({ secret, sequence: 0, entries: restored === undefined ? [] : [restored], sync: () => Effect.void }) })))).pipe(Layer.provide([layerAead, layerSecureRandom]));
    const connected = yield* McpTest.makeClient(
        Server.make({ retention: Duration.minutes(5), limit: 64, within: Duration.minutes(1), implementation: { name: scheme, version: '1.0.0' } }).pipe(
            Effect.flatMap((server) => server.install(app)),
            Layer.effectDiscard,
            Layer.provide([layerAead, layerSecureRandom, layer, persisted]),
            Layer.orDie,
        ),
        { protocols: [McpProtocol.v2025_11_25] },
    );
    const handle = yield* Ref.make<string | undefined>(restored?.handle);
    const run = Effect.fnUntraced(function* <A, E>(task: Effect.Effect<A, E, Services>) {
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
    return { run, running, events, watches, states: (yield* Deferred.await(service)).states };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixtures = {
    fixture,
    container: (ref: number, locator: string, options: { readonly title: string; readonly children: readonly Element[] } & Partial<typeof Element.cases.container.Type>) => Element.cases.container.make({ ref, locator, kind: 'window', ...options }),
    control: (ref: number, locator: string, { text, ...options }: { readonly text: string } & Partial<typeof Element.cases.control.Type>) => Element.cases.control.make({ ref, locator, label: { text }, kind: 'action', ...options }),
    tree,
    index: (elements: readonly Element[], map = InterfaceMap.empty) => new InterfaceIndex({ instance: live.instance, tree: tree(0, elements), map, snapshots: HashMap.empty(), unvisited: HashMap.empty(), routes: HashMap.empty(), filled: HashMap.empty() }),
    live,
    row,
    window,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixtures };
