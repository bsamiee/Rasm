import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { listen } from '@rasm/object-model/listen';
import type { Specifier } from '@rasm/object-model/specifier';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import fs from 'adobe:fs';
import uxp, { entrypoints, type File } from 'adobe:uxp';
import { Array, Cause, Clock, Context, Duration, Effect, Fiber, FiberMap, Layer, Logger, ManagedRuntime, Option, Path, PlatformError, Predicate, Record, Schema, Scope, ScopedRef, Semaphore, Stream, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient } from 'effect/http';
import type { Rpc, RpcGroup } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { glyphColor } from '#/glyph-color';
import { UxpHost } from '#/host';
import { UxpManifest } from '#/manifest';
import { UxpPeer } from '#/peer';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = `plugin:/${UxpManifest.file}`;

// --- [TYPES] ---------------------------------------------------------------------------

type Services<S = never> = Layer.Success<typeof platform> | UxpPlugin | NoInfer<S>;
type Described<R> = Parameters<typeof InterfaceDescription.serve<Error, R, Error, R>>[0];

const platform = Layer.mergeAll(
    Effect.map(Clock.Clock, (base) => {
        const nanos = { currentTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(base.currentTimeMillisUnsafe()), monotonicTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(performance.now()) };
        return { ...nanos, currentTimeMillisUnsafe: base.currentTimeMillisUnsafe.bind(base), currentTimeMillis: base.currentTimeMillis, sleep: base.sleep.bind(base), currentTimeNanos: Effect.sync(nanos.currentTimeNanosUnsafe), monotonicTimeNanos: Effect.sync(nanos.monotonicTimeNanosUnsafe) };
    }).pipe(Layer.effect(Clock.Clock)),
    Layer.succeed(UxpHost, { uxp, fs }),
    Layer.succeed(Logger.LogToStderr, true),
    Path.layer,
    Socket.layerWebSocketConstructorGlobal,
);

const logFailure = <A, X, R>(effect: Effect.Effect<A, X, R>) => effect.pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly<X>), Effect.logError));

class UxpPlugin extends Context.Service<UxpPlugin>()('@rasm/uxp/plugin/UxpPlugin', {
    make: UxpHost.use(({ fs: files }) => Effect.try({ try: () => files.readFileSync(MANIFEST, 'utf-8'), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString', pathOrDescriptor: MANIFEST, cause }) }).pipe(Effect.flatMap(decodeIdentity))),
}) {
    static readonly theme = Stream.unwrap(
        Effect.gen(function* () {
            const { theme } = yield* decodeThemeDocument(document);
            const current = Effect.try({ try: (): unknown => theme.getCurrent(), catch: ObjectModelError.refused('current theme') });
            const updates = listen<readonly [unknown]>('theme updates', { add: theme.onUpdated.addListener.bind(theme.onUpdated), remove: theme.onUpdated.removeListener.bind(theme.onUpdated) }).pipe(Stream.map(Array.headNonEmpty));
            return current.pipe(Stream.fromEffect, Stream.concat(updates));
        }),
    ).pipe(Stream.mapEffect((theme) => decodeTheme(theme)));
    static readonly serve = Effect.fnUntraced(
        function* <I, A, E, S = never, EL = never, F = never>(
            application: Context.Key<I, A> & {
                readonly make: Effect.Effect<A, E, Services | Scope.Scope>;
                readonly application?: Effect.Effect<UxpPeer['application'], Error, Services<I | S>>;
                readonly execute?: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, Error, Services<I | S>>;
                readonly render?: (target: Specifier, file: File) => Effect.Effect<void, Error, Services<I | S>>;
                readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, Error, Services<I | S>>;
                readonly suppressDialogs?: Effect.Effect<unknown, ObjectModelError, Scope.Scope | Services<I | S>>;
                readonly interface?: Described<Services<I | S>>;
            },
            {
                layer,
                interface: source = application.interface,
                tools,
                commands = {},
                panels = {},
            }: {
                readonly layer?: Layer.Layer<S, EL, I | Services>;
                readonly interface?: Described<Services<I | S>> | undefined;
                readonly tools?: readonly [typeof PeerTools.Rpcs, Layer.Layer<Rpc.ToHandler<RpcGroup.Rpcs<typeof PeerTools.Rpcs>>, Error, Services<I | S>>];
                readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, Services<I | S>>>;
                readonly panels?: Record.ReadonlyRecord<string, (root: HTMLElement, exclusive: Effect.Effect<void, ObjectModelError, Scope.Scope>) => Effect.Effect<void, F, Scope.Scope | Services<I | S>>>;
            } = {},
        ) {
            const [manifest, hostEntrypoints, hostServices, permit] = yield* Effect.all([UxpPlugin.make, decodeEntrypoints(entrypoints), Effect.context<Layer.Success<typeof platform>>().pipe(Effect.map(Context.pick(UxpHost, Path.Path, Socket.WebSocketConstructor, Clock.Clock, Logger.LogToStderr))), Semaphore.make(1)]);
            const { execute, render, events = Stream.empty, suppressDialogs = Effect.void } = application;
            const exclusive = Semaphore.takeScoped(permit, 1).pipe(Effect.andThen(suppressDialogs), Effect.asVoid);
            const described = UndefinedOr.map(source, (stated) => InterfaceDescription.serve(stated));
            const linked = Option.match(UxpManifest.endpoint(manifest), {
                onNone: () => Effect.void,
                onSome: (endpoint) =>
                    UxpPeer.connect({
                        endpoint,
                        plugin: manifest.id,
                        application: application.application ?? UxpHost.application,
                        exclusive,
                        events: Stream.merge(events, described?.pointer ?? Stream.empty),
                        protocol: [
                            ...Array.map(Array.fromNullishOr(execute), (run) => [UxpPeer.Evaluate, UxpPeer.Evaluate.toLayer({ evaluate: ({ code, label }) => Effect.map(run(code, label), (result) => ({ result })) })] as const),
                            ...Array.map(Array.fromNullishOr(render), (write) => [UxpPeer.Render, UxpPeer.Render.toLayer({ render: ({ target }) => UxpHost.renderFile((file) => write(target, file)) })] as const),
                            ...Array.map(Array.fromNullishOr(described), ({ handlers }) => [InterfaceDescription.Rpcs, handlers] as const),
                            ...Array.fromNullishOr(tools),
                        ],
                    }),
            });
            const startup = Layer.effectDiscard(
                Effect.gen(function* () {
                    yield* Stream.runForEach(Stream.fromEventListener<PromiseRejectionEvent>(globalThis, 'unhandledrejection'), ({ reason }) => Effect.logError('unhandled rejection', Cause.die(reason))).pipe(Effect.forkScoped);
                    yield* linked.pipe(logFailure, Effect.forkScoped);
                }),
            );
            const services = startup.pipe(
                Layer.provideMerge(Layer.provideMerge(Layer.mergeAll(Layer.empty, ...Array.fromNullishOr(layer)), Layer.effect(application, application.make))),
                Layer.provideMerge([Layer.succeed(UxpPlugin, manifest), Layer.provide(OtlpTelemetry.layer({ resource: { serviceName: manifest.id } }), FetchHttpClient.layer)]),
                Layer.provideMerge(Layer.succeedContext(hostServices)),
            );
            const runtime = yield* Effect.acquireRelease(
                Effect.sync(() => ManagedRuntime.make(services)),
                Struct.get('disposeEffect'),
            );
            const runPanel = <X>(effect: Effect.Effect<unknown, X, Services<I | S>>): Promise<void> => runtime.runPromise(effect.pipe(logFailure, Effect.asVoid));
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
                                                    const context = yield* Effect.context<Services<I | S>>();
                                                    yield* Stream.runForEach(UxpPlugin.theme, (theme) => Effect.try({ try: () => Object.assign(element.style, { color: glyphColor(manifest.host.app, theme).toHex() }), catch: ObjectModelError.refused('panel theme') })).pipe(logFailure, Effect.forkScoped);
                                                    return yield* body(
                                                        element,
                                                        Effect.updateContext(exclusive, (scope: Context.Context<Scope.Scope>) => Context.merge(context, scope)),
                                                    );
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
            return yield* Effect.never;
        },
        Effect.scoped,
        logFailure,
        Effect.provide(platform),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntrypoints = Schema.decodeUnknownEffect(Schema.Struct({ setup: HostObject.Callable }));
const decodeThemeDocument = Schema.decodeUnknownEffect(Schema.Struct({ theme: HostObject({ getCurrent: HostObject.Callable, onUpdated: Schema.Struct({ addListener: HostObject.Callable, removeListener: HostObject.Callable }) }) }));
const decodeElement = Schema.decodeUnknownEffect(Schema.declare((value): value is HTMLElement => value instanceof HTMLElement));
const decodeTheme = Schema.decodeUnknownEffect(UxpManifest.Theme);
const decodeIdentity = Schema.decodeEffect(UxpManifest.Identity);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPlugin };
