import { HostError } from '@rasm/object-model/host-error';
import { HostObject } from '@rasm/object-model/host-object';
import { Peer } from '@rasm/rpc/peer';
import { layer } from '@rasm/telemetry/otlp';
import fs from 'adobe:fs';
import uxp, { entrypoints } from 'adobe:uxp';
import { formatHex8 } from 'culori/fn';
import { Array, Cache, Cause, Context, Duration, Effect, Exit, Fiber, FiberHandle, FiberSet, Layer, ManagedRuntime, type Path, PlatformError, Predicate, Record, Schema, Scope, ScopedRef, Stream, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { Rpc, type RpcGroup, RpcSerialization } from 'effect/rpc';
import type { Socket } from 'effect/socket';
import { UxpHost } from '#/host';
import { UxpManifest } from '#/manifest.shared';
import { UxpPeer } from '#/peer.shared';

// --- [TYPES] ---------------------------------------------------------------------------

type Panel<F> = (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, UxpHost | UxpPlugin>) => void) => Effect.Effect<void, F, Scope.Scope | UxpHost | UxpPlugin>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = `plugin:/${UxpManifest.file}`;

// --- [MODELS] --------------------------------------------------------------------------

const Entrypoints = Schema.Struct({ setup: HostObject.Callable });
const ThemeDocument = Schema.Struct({ theme: HostObject({ getCurrent: HostObject.Callable, onUpdated: Schema.Struct({ addListener: HostObject.Callable, removeListener: HostObject.Callable }) }) });
const WebSocketUrl = Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'ws:' || protocol === 'wss:'));

// --- [SERVICES] ------------------------------------------------------------------------

class UxpPlugin extends Context.Service<UxpPlugin, typeof UxpManifest.Identity.Type>()('@rasm/uxp/plugin/UxpPlugin') {
    static readonly theme = Effect.suspend(() => Schema.decodeUnknownEffect(ThemeDocument)(document)).pipe(
        Effect.map(({ theme }) =>
            Stream.concat(
                Stream.fromEffect(Effect.try({ try: (): unknown => theme.getCurrent(), catch: HostError.refused('current theme') })),
                Stream.map(UxpHost.listen<readonly [unknown]>('theme updates', { add: (listener) => theme.onUpdated.addListener(listener), remove: (listener) => theme.onUpdated.removeListener(listener) }), Array.headNonEmpty),
            ),
        ),
        Stream.unwrap,
        Stream.mapEffect((theme) => Schema.decodeUnknownEffect(UxpManifest.Theme)(theme)),
    );
    static readonly serve = <E = never, F = never>({
        layer: served = Layer.empty,
        commands = {},
        panels = {},
    }: {
        readonly layer?: Layer.Layer<never, E, UxpHost | UxpPlugin | Path.Path | Socket.WebSocketConstructor>;
        readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, UxpHost | UxpPlugin>>;
        readonly panels?: Record.ReadonlyRecord<string, Panel<F>>;
    }): void => {
        const hostLayer = UxpHost.layer({ uxp, fs });
        Effect.gen(function* () {
            const [manifest, { setup }] = yield* Effect.all([
                Effect.try({ try: () => fs.readFileSync(MANIFEST, 'utf-8'), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString', pathOrDescriptor: MANIFEST, cause }) }).pipe(Effect.flatMap(Schema.decodeEffect(UxpManifest.Identity))),
                Schema.decodeUnknownEffect(Entrypoints)(entrypoints),
            ]);
            const rejections = Stream.runForEach(Stream.fromEventListener<PromiseRejectionEvent>(globalThis, 'unhandledrejection'), ({ reason }) => Effect.logError('Unhandled rejection', Cause.die(reason))).pipe(Effect.forkScoped, Layer.effectDiscard);
            const runtime = ManagedRuntime.make(Layer.merge(served, rejections).pipe(Layer.provideMerge(Layer.succeed(UxpPlugin)(manifest)), Layer.provideMerge(Layer.provide(layer({ resource: { serviceName: manifest.id } }), FetchHttpClient.layer)), Layer.provideMerge(hostLayer)));
            const [commandHandlers, panelHandlers] = yield* Effect.all([
                Effect.all(Record.map(commands, (command) => Effect.map(FiberHandle.make<unknown, F>(), (running) => ({ run: () => runtime.runPromise(Effect.flatMap(FiberHandle.run(running, logFailure(command)), Fiber.join)), cancel: () => runtime.runPromise(FiberHandle.clear(running)) })))),
                Effect.all(Record.map(panels, (each) => panel(runtime, each))),
            ]).pipe(Scope.provide(runtime.scope));
            yield* Effect.sync(() => setup.call(entrypoints, { plugin: { create: () => runtime.runPromise(Effect.void) }, commands: commandHandlers, panels: panelHandlers } satisfies Pick<Parameters<typeof entrypoints.setup>[0], 'plugin' | 'commands' | 'panels'>));
        }).pipe(Effect.tapCause(Effect.logError), Effect.provide(hostLayer), Effect.runFork);
    };
    static readonly dial = <Rpcs extends Rpc.Any, EA, RA, EH, RH, RD = never, EE extends Error = never, RE = never>({
        application,
        group,
        handlers,
        events = Stream.empty,
        dialogs = Effect.void,
    }: {
        readonly application: Effect.Effect<UxpPeer['application'], EA, RA>;
        readonly group: RpcGroup.RpcGroup<Rpcs>;
        readonly handlers: Layer.Layer<Rpc.ToHandler<Rpcs>, EH, RH>;
        readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, EE, RE>;
        readonly dialogs?: Effect.Effect<unknown, HostError, Scope.Scope | RD>;
    }) => {
        const peer = Cache.makeWith(() => Effect.all({ application, plugin: UxpPlugin.useSync(Struct.get('id')) }).pipe(Effect.flatMap((identity) => Effect.orDie(Schema.encodeEffect(UxpPeer)(UxpPeer.make(identity))))), { capacity: 1, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        const suppressed = UxpPeer.dialogs(dialogs);
        const url = UxpPlugin.use(({ id, requiredPermissions: { network } }) =>
            Effect.fromOption(
                Array.findFirst(Array.ensure(network?.domains ?? []), (domain) => Schema.decodeOption(WebSocketUrl)(domain)),
                () => new Cause.NoSuchElementError(`${id} manifest: requiredPermissions.network.domains lists no WebSocket URL`),
            ),
        );
        const served = UxpPeer.group(group);
        const servedHandlers = Layer.mergeAll(handlers, suppressed, UxpPeer.Events.toLayer({ events: () => Rpc.fork(events) }));
        return Effect.all([url, peer]).pipe(
            Effect.flatMap(([at, identity]) => Layer.launch(Peer.dial(served, { url: new URL(UxpPeer.path, at), peer: Cache.get(identity, undefined), concurrency: 1 }).pipe(Layer.provide([servedHandlers, RpcSerialization.layerJson])))),
            logFailure,
            Effect.forkScoped,
            Layer.effectDiscard,
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const logFailure = <A, X, R>(effect: Effect.Effect<A, X, R>) => effect.pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly<X>), Effect.logError));
const applyTheme = Effect.fnUntraced(function* (root: HTMLElement) {
    const { host } = yield* UxpPlugin;
    yield* Stream.runForEach(UxpPlugin.theme, (theme) => Effect.sync(() => Object.assign(root.style, { color: formatHex8(UxpManifest.fill(host.app, theme)) })));
});
const panel = Effect.fnUntraced(function* <E, F>(runtime: ManagedRuntime.ManagedRuntime<UxpHost | UxpPlugin, E>, body: Panel<F>) {
    const held = yield* ScopedRef.fromAcquire(Effect.void);
    const run = <X>(effect: Effect.Effect<unknown, X, UxpHost | UxpPlugin>): Promise<void> => runtime.runPromise(effect.pipe(logFailure, Effect.asVoid));
    const fork = Effect.fnUntraced(
        function* (element: HTMLElement) {
            const runFork = yield* FiberSet.makeRuntime<UxpHost | UxpPlugin, unknown, never>();
            yield* applyTheme(element).pipe(logFailure, Effect.forkScoped);
            return yield* body(element, (work) => {
                work.pipe(logFailure, Effect.ignore, runFork);
            });
        },
        (effect) => effect.pipe(logFailure, Effect.forkScoped, Effect.asVoid),
    );
    return {
        show: (root?: unknown): Promise<void> => run(Effect.flatMap(Schema.decodeUnknownEffect(Schema.instanceOf(HTMLElement))(root), (element) => ScopedRef.set(held, fork(element)))),
        hide: (): Promise<void> => run(ScopedRef.set(held, Effect.void)),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPlugin };
