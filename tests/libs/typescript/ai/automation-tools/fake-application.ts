import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import type { Target } from '@rasm/automation-tools/target';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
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
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Context, Deferred, Effect, type Exit, Fiber, FiberDiagnostics, Layer, Option, Queue, Ref, Result, Schema, type Scope, Stream, SubscriptionRef } from 'effect';
import { McpProtocol, type McpSchema, McpTest, Tool, Toolkit } from 'effect/ai';
import { KeyValueStore } from 'effect/persistence';
import type { Rpc, RpcGroup } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

type Held = Target | AutomationClient | InterfaceMaps;

const Probe = Toolkit.make(Tool.make('probe', { description: 'Runs a tool of the program that serves the others', success: Schema.Struct({ complete: Schema.Boolean }), dependencies: [Handle] }));
const Answer = Schema.StructWithRest(Schema.Struct({ handle: Schema.optionalKey(Schema.String), notices: Schema.Array(Schema.Json).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }), [Schema.Record(Schema.String, Schema.Json)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const decodeEntry = Schema.decodeUnknownSync(InterfaceMap.Entry);
const decodeAnswer = Schema.decodeUnknownEffect(Answer);
const decodeRefusal = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ failure: Schema.String, handle: Schema.optionalKey(Schema.String) })));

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
const target = new ApplicationInterface({ application: installation, live: instance, source: Effect.succeedNone });
const stats = ({ first = '2026-01-01T00:00:00Z', ...stated }: { readonly first?: string; readonly lastBuild?: string } = {}) => ({ seen: 1, missed: 0, first, last: first, lastOpened: first, persistent: true, unexplained: [], ...stated });
const remembered = (text: string, stated?: Parameters<typeof stats>[0]) => ({ kind: 'action', role: 'AXButton', positional: false, label: { text }, stats: stats(stated) });
const unexpected = () => Effect.die(new Error('unexpected host call'));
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
        readonly running?: readonly Instance[];
        readonly map?: InterfaceMap;
        readonly read?: (scope: typeof InterfaceTree.Scope.Type) => Effect.Effect<InterfaceTree, AutomationError>;
        readonly client?: { readonly [R in Exclude<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' | 'subscribe' }> as R['_tag']]?: (payload: Rpc.Payload<R>) => Effect.Effect<Rpc.Success<R>, Rpc.Error<R>> } & {
            readonly launch?: (payload: Rpc.Payload<Extract<RpcGroup.Rpcs<typeof AutomationRpcs>, { readonly _tag: 'launch' }>>) => Stream.Stream<typeof AutomationRpcs.LaunchEvent.Type>;
        };
        readonly catalog?: Partial<ApplicationCatalog['Service']>;
        readonly session?: typeof AutomationRpcs.LoginSession.Type;
        readonly pressure?: Host['Service']['pressure'];
        readonly toolkit?: Parameters<typeof AutomationToolkit.layerNoDeps>[0];
        readonly store?: Layer.Layer<KeyValueStore.KeyValueStore>;
        readonly handle?: string;
    }) => Effect.Effect<
        {
            readonly call: (name: string, given?: Readonly<Record<string, Schema.Json>>) => Effect.Effect<Pick<McpSchema.CallToolResult, 'content'> & { readonly value: Readonly<Record<string, Schema.Json>>; readonly notices: readonly Schema.Json[]; readonly handle: string }, Error | McpSchema.McpErrorBase>;
            readonly run: <A, E>(task: Effect.Effect<A, E, Handle | Held>) => Effect.Effect<{ readonly value: A; readonly notices: readonly Schema.Json[] }, E | Error | McpSchema.McpErrorBase>;
            readonly client: McpTest.Client;
            readonly list: (rows: readonly Instance[]) => Effect.Effect<void>;
            readonly publish: (event: InstanceEvent) => Effect.Effect<void>;
            readonly watches: SubscriptionRef.SubscriptionRef<readonly Parameters<AutomationClient['Service']['watch']>[0][]>;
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
    entry: (title, controls, { openers = [], ...stated } = {}) => decodeEntry({ container: { title, kind: 'window', modal: false, readings: [], stats: stats(stated), openers: openers.map((opener) => ({ ...opener, stats: stats(stated) })) }, controls }),
    supervised: (task) => Effect.flatMap(FiberDiagnostics.make(), (diagnostics) => task(FiberDiagnostics.settle(diagnostics)).pipe(Effect.scoped, Effect.withSupervisor(diagnostics))),
    container: (ref, locator, options) => InterfaceElement.cases.container.make({ ref, locator, kind: 'window', ...options }),
    control: (ref, locator, { text, ...options }) => InterfaceElement.cases.control.make({ ref, locator, label: { text }, kind: 'action', ...options }),
    open: Effect.fnUntraced(function* ({ running = [instance], map = InterfaceMap.empty, read = () => Effect.succeed({ sequence: 0, elements: [] }), client: answers = {}, catalog = {}, session, pressure = host.pressure, toolkit, store = KeyValueStore.layerMemory, handle: restored } = {}) {
        const [pushes, watches, stored, pending, handle] = yield* Effect.all([
            Queue.unbounded<typeof AutomationRpcs.Event.Type>(),
            SubscriptionRef.make<readonly Parameters<AutomationClient['Service']['watch']>[0][]>([]),
            Ref.make(map),
            Queue.unbounded<Effect.Effect<void, never, Handle | Held>>(),
            Ref.make(Option.fromUndefinedOr(restored)),
        ]);

        // --- [APPLICATION]

        const requests = AutomationRpcs.toLayer({
            installations: unexpected,
            installation: unexpected,
            pasteboard: unexpected,
            query: unexpected,
            actions: unexpected,
            intern: unexpected,
            installationsOpening: unexpected,
            act: unexpected,
            activate: unexpected,
            quit: unexpected,
            dictionary: unexpected,
            execute: unexpected,
            capture: unexpected,
            screen: unexpected,
            scale: unexpected,
            diagnostics: unexpected,
            launch: () => Stream.die(new Error('unexpected launch')),
            watch: (request) => SubscriptionRef.update(watches, Array.append(request)).pipe(Effect.as(instance)),
            release: () => Effect.void,
            interface: ({ scope }) => read(scope),
            subscribe: () => Stream.fromQueue(pushes).pipe(Stream.mapEffect((event) => Effect.orDie(encodeEvent(event)))),
            ...answers,
        });
        const { Event } = AutomationRpcs;
        yield* Queue.offerAll(pushes, [...(session === undefined ? [] : [Event.cases.session.make({ read: Result.succeed(session) })]), Event.cases.installations.make({ installations: [installation], unreadable: [] }), Event.cases.instances.make({ read: Result.succeed(running) })]);
        const connected = yield* Layer.build(AutomationClient.layerHandlers.pipe(Layer.provide(requests)));
        const automation = Context.get(connected, AutomationClient);
        const application = Context.mergeAll(
            connected,
            Context.make(ApplicationCatalog, {
                entries: Effect.succeed([installation]),
                byBundle: Effect.succeed({ [installation.url.href]: installation }),
                changes: Stream.succeed([installation]),
                find: () => Effect.succeed(installation),
                findUnclaimed: () => Effect.succeed(installation),
                owner: () => Effect.succeedNone,
                ...catalog,
            }),
            Context.make(InterfaceMaps, { read: () => Effect.map(Ref.get(stored), (held) => ({ en: held })), use: (_, use) => use({ present: Ref.get(stored), modify: (step) => Ref.modify(stored, step), update: (step) => Ref.update(stored, step).pipe(Effect.as(undefined)) }) }),
            Context.make(Host, { ...host, pressure }),
        );

        // --- [SERVER]

        const probe = Server.toolkit(Probe).pipe(
            Layer.provide(
                Probe.toLayer(
                    Effect.map(Effect.context<Held>(), (built) => ({
                        probe: () =>
                            Effect.flatten(Queue.take(pending)).pipe(
                                Effect.updateContext((request: Context.Context<Handle>) => Context.merge(built, request)),
                                Effect.as({ complete: true }),
                            ),
                    })),
                ),
            ),
        );
        const registrations = probe.pipe(Layer.provideMerge(AutomationToolkit.layerNoDeps({ longestSide: 640, ...toolkit })), Layer.provideMerge(Layer.succeedContext(application)));
        const client = yield* McpTest.makeClient(Server.layer({ name: 'automation', version: '1.0.0', registrations, store }).pipe(Layer.provide([layerAead, layerSecureRandom]), Layer.orDie), { protocols: [McpProtocol.v2025_11_25] });
        const call = Effect.fnUntraced(function* (name: string, given: Readonly<Record<string, Schema.Json>> = {}) {
            const { content, isError, structuredContent } = yield* client.callTool({ name, arguments: { ...given, ...Option.getOrUndefined(Option.bindTo(yield* Ref.get(handle), 'handle')) } });
            const text = content.flatMap((block) => (block.type === 'text' ? [block.text] : [])).join('\n');
            const refusal = decodeRefusal(text);
            const { handle: issued, notices, ...value } = isError === true ? { notices: [], ...Option.getOrUndefined(refusal) } : yield* decodeAnswer(structuredContent);
            yield* Ref.update(handle, (prior) => Option.orElse(Option.fromUndefinedOr(issued), () => prior));
            return isError === true ? yield* new Cause.UnknownError(content, Option.match(refusal, { onNone: () => text, onSome: ({ failure }) => failure })) : { value, notices, content, handle: yield* Effect.flatMap(Ref.get(handle), Effect.fromOption) };
        });
        const run = Effect.fnUntraced(function* <A, E>(task: Effect.Effect<A, E, Handle | Held>) {
            const done = yield* Deferred.make<Exit.Exit<A, E>>();
            yield* Queue.offer(
                pending,
                task.pipe(
                    Effect.exit,
                    Effect.flatMap((exit) => Deferred.succeed(done, exit)),
                    Effect.asVoid,
                ),
            );
            const { notices } = yield* call('probe');
            return { value: yield* Effect.flatten(Deferred.await(done)), notices };
        });
        return {
            call,
            run,
            client,
            watches,
            list: Effect.fnUntraced(function* (rows: readonly Instance[]) {
                const applied = yield* automation.instances.changes.pipe(Stream.drop(1), Stream.runHead, Effect.forkChild({ startImmediately: true }));
                yield* Queue.offer(pushes, Event.cases.instances.make({ read: Result.succeed(rows) }));
                yield* Fiber.join(applied);
            }),
            publish: (event) => Effect.asVoid(Queue.offer(pushes, Event.cases.changed.make({ read: Result.succeed(event) }))),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeApplication };
