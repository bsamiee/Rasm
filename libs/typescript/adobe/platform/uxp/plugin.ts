import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { Peer } from '@rasm/rpc/transport/peer';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import fs from 'adobe:fs';
import uxp, { entrypoints } from 'adobe:uxp';
import { Array, Cause, Context, Duration, Effect, Exit, Fiber, FiberMap, FiberSet, Function, flow, Layer, ManagedRuntime, type Path, PlatformError, Predicate, Record, Schema, Scope, ScopedRef, Stream } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { Rpc, type RpcGroup, RpcSerialization } from 'effect/rpc';
import type { Socket } from 'effect/socket';
import { UxpHost, uxpHostLayer } from '#/host';
import { UxpManifest } from '#/manifest';
import { fill } from '#/manifest-theme';
import { UxpPeer } from '#/peer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = `plugin:/${UxpManifest.file}`;

// --- [MODELS] --------------------------------------------------------------------------

const decodeEntrypoints = Schema.decodeUnknownEffect(Schema.Struct({ setup: HostObject.Callable }));
const decodeThemeDocument = Schema.decodeUnknownEffect(Schema.Struct({ theme: HostObject({ getCurrent: HostObject.Callable, onUpdated: Schema.Struct({ addListener: HostObject.Callable, removeListener: HostObject.Callable }) }) }));
const decodeWebSocketUrl = Schema.decodeOption(Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'ws:' || protocol === 'wss:')));
const decodeElement = Schema.decodeUnknownEffect(Schema.declare((value): value is HTMLElement => value instanceof HTMLElement));
const decodeTheme = Schema.decodeUnknownEffect(UxpManifest.Theme);
const decodeIdentity = Schema.decodeEffect(UxpManifest.Identity);
const encodePeer = Schema.encodeEffect(UxpPeer);

// --- [SERVICES] ------------------------------------------------------------------------

class UxpPlugin extends Context.Service<UxpPlugin, typeof UxpManifest.Identity.Type>()('@rasm/uxp/plugin/UxpPlugin') {
    static readonly theme = Stream.unwrap(
        Effect.gen(function* () {
            const { theme } = yield* decodeThemeDocument(document);
            const current = Effect.try({ try: (): unknown => theme.getCurrent(), catch: ObjectModelError.refused('current theme') });
            const updates = UxpHost.listen<readonly [unknown]>('theme updates', {
                add: theme.onUpdated.addListener.bind(theme.onUpdated),
                remove: theme.onUpdated.removeListener.bind(theme.onUpdated),
            }).pipe(Stream.map(Array.headNonEmpty));
            return current.pipe(Stream.fromEffect, Stream.concat(updates));
        }),
    ).pipe(Stream.mapEffect((theme) => decodeTheme(theme)));
    static readonly serve = <R = never, E = never, F = never>(
        options:
            | {
                  readonly layer?: undefined;
                  readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, UxpHost | UxpPlugin>>;
                  readonly panels?: Record.ReadonlyRecord<string, (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, UxpHost | UxpPlugin>) => void) => Effect.Effect<void, F, Scope.Scope | UxpHost | UxpPlugin>>;
              }
            | {
                  readonly layer: Layer.Layer<R, E, UxpHost | UxpPlugin | Path.Path | Socket.WebSocketConstructor>;
                  readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, UxpHost | UxpPlugin | NoInfer<R>>>;
                  readonly panels?: Record.ReadonlyRecord<string, (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, UxpHost | UxpPlugin | NoInfer<R>>) => void) => Effect.Effect<void, F, Scope.Scope | UxpHost | UxpPlugin | NoInfer<R>>>;
              },
    ): void => (options.layer === undefined ? servePlugin(Layer.empty, options.commands ?? {}, options.panels ?? {}) : servePlugin(options.layer, options.commands ?? {}, options.panels ?? {}));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const logFailure = <A, X, R>(effect: Effect.Effect<A, X, R>) => effect.pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly<X>), Effect.logError));
const servePlugin = <R, E, F>(
    layer: Layer.Layer<R, E, UxpHost | UxpPlugin | Path.Path | Socket.WebSocketConstructor>,
    commands: Record.ReadonlyRecord<string, Effect.Effect<void, F, UxpHost | UxpPlugin | R>>,
    panels: Record.ReadonlyRecord<string, (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, UxpHost | UxpPlugin | R>) => void) => Effect.Effect<void, F, Scope.Scope | UxpHost | UxpPlugin | R>>,
): void => {
    const hostLayer = uxpHostLayer({ uxp, fs });
    Effect.gen(function* () {
        const [manifest, hostEntrypoints] = yield* Effect.all([
            Effect.try({ try: () => fs.readFileSync(MANIFEST, 'utf-8'), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString', pathOrDescriptor: MANIFEST, cause }) }).pipe(Effect.flatMap(decodeIdentity)),
            decodeEntrypoints(entrypoints),
        ]);
        const rejections = Stream.runForEach(Stream.fromEventListener<PromiseRejectionEvent>(globalThis, 'unhandledrejection'), ({ reason }) => Effect.logError('unhandled rejection', Cause.die(reason))).pipe(Effect.forkScoped, Layer.effectDiscard);
        const runtime = layer.pipe(Layer.merge(rejections), Layer.provideMerge([Layer.succeed(UxpPlugin, manifest), Layer.provide(OtlpTelemetry.layerFromConfig({ resource: { serviceName: manifest.id } }), FetchHttpClient.layer)]), Layer.provideMerge(hostLayer), ManagedRuntime.make);
        const runPanel = <X>(effect: Effect.Effect<unknown, X, UxpHost | UxpPlugin | R>): Promise<void> => runtime.runPromise(effect.pipe(logFailure, Effect.asVoid));
        const [commandHandlers, panelHandlers] = yield* Effect.all([
            Effect.map(FiberMap.make<string, unknown, F>(), (running) => Record.map(commands, (command, id) => ({ run: () => runtime.runPromise(FiberMap.run(running, id, logFailure(command)).pipe(Effect.flatMap(Fiber.join))), cancel: () => runtime.runPromise(FiberMap.remove(running, id)) }))),
            Effect.all(
                Record.map(
                    panels,
                    Effect.fnUntraced(function* (body) {
                        const slot = yield* ScopedRef.fromAcquire(Effect.void);
                        return {
                            show: (root?: unknown): Promise<void> =>
                                decodeElement(root).pipe(
                                    Effect.flatMap((element) =>
                                        ScopedRef.set(
                                            slot,
                                            Effect.gen(function* () {
                                                const runFork = yield* FiberSet.makeRuntime<UxpHost | UxpPlugin | R, unknown, never>();
                                                yield* Stream.runForEach(UxpPlugin.theme, (theme) => Effect.try({ try: () => Object.assign(element.style, { color: fill(manifest.host.app, theme).toHex() }), catch: ObjectModelError.refused('panel theme') })).pipe(logFailure, Effect.forkScoped);
                                                return yield* body(element, flow(logFailure, Effect.ignoreCause, runFork, Function.constVoid));
                                            }).pipe(logFailure, Effect.forkScoped, Effect.asVoid),
                                        ),
                                    ),
                                    runPanel,
                                ),
                            hide: (): Promise<void> => slot.pipe(ScopedRef.set(Effect.void), runPanel),
                        };
                    }),
                ),
            ),
        ]).pipe(Scope.provide(runtime.scope));
        yield* Effect.sync(() => hostEntrypoints.setup.call(entrypoints, { plugin: { create: () => runtime.runPromise(Effect.void) }, commands: commandHandlers, panels: panelHandlers } satisfies Pick<Parameters<typeof entrypoints.setup>[0], 'plugin' | 'commands' | 'panels'>));
    }).pipe(Effect.tapCause(Effect.logError), Effect.provide(hostLayer), Effect.runFork);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const dial = <Rpcs extends Rpc.Any, EA, RA, EH, RH, RD = never, EE extends Error = never, RE = never>({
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
    readonly dialogs?: Effect.Effect<unknown, ObjectModelError, Scope.Scope | RD>;
}) =>
    Effect.gen(function* () {
        const manifest = yield* UxpPlugin;
        const endpoint = yield* Effect.fromOption(
            Array.findFirst(Array.ensure(manifest.requiredPermissions.network?.domains ?? []), (domain) => decodeWebSocketUrl(domain)),
            () => new Cause.NoSuchElementError(`${manifest.id} manifest: requiredPermissions.network.domains lists no WebSocket URL`),
        );
        const identity = yield* Effect.cachedWithTTL(
            Effect.flatMap(application, (app) => Effect.orDie(encodePeer(UxpPeer.make({ application: app, plugin: manifest.id })))),
            (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
        );
        return yield* Layer.launch(Peer.dial(UxpPeer.group(group), { url: new URL(UxpPeer.path, endpoint), peer: identity, concurrency: 1 }).pipe(Layer.provide([Layer.mergeAll(handlers, UxpPeer.dialogs(dialogs), UxpPeer.Events.toLayer({ events: () => Rpc.fork(events) })), RpcSerialization.layerJson])));
    }).pipe(logFailure, Effect.forkScoped, Layer.effectDiscard);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPlugin, dial };
