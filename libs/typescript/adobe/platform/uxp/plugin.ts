import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import fs from 'adobe:fs';
import uxp, { entrypoints } from 'adobe:uxp';
import { Array, Cause, Clock, Context, Duration, Effect, Fiber, FiberMap, FiberSet, Function, flow, Layer, Logger, ManagedRuntime, Path, PlatformError, Predicate, Record, Schema, Scope, ScopedRef, Stream } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { Socket } from 'effect/socket';
import { UxpHost } from '#/host';
import { UxpManifest } from '#/manifest';
import { fill } from '#/manifest-theme';

// --- [TYPES] ---------------------------------------------------------------------------

type HostServices = UxpHost | Path.Path | Socket.WebSocketConstructor;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = `plugin:/${UxpManifest.file}`;

// --- [MODELS] --------------------------------------------------------------------------

const decodeEntrypoints = Schema.decodeUnknownEffect(Schema.Struct({ setup: HostObject.Callable }));
const decodeThemeDocument = Schema.decodeUnknownEffect(Schema.Struct({ theme: HostObject({ getCurrent: HostObject.Callable, onUpdated: Schema.Struct({ addListener: HostObject.Callable, removeListener: HostObject.Callable }) }) }));
const decodeElement = Schema.decodeUnknownEffect(Schema.declare((value): value is HTMLElement => value instanceof HTMLElement));
const decodeTheme = Schema.decodeUnknownEffect(UxpManifest.Theme);
const decodeIdentity = Schema.decodeEffect(UxpManifest.Identity);

// --- [OPERATIONS] ----------------------------------------------------------------------

const host = Layer.mergeAll(
    Effect.map(Clock.Clock, (base) => {
        const nanos = {
            currentTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(base.currentTimeMillisUnsafe()),
            monotonicTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(performance.now()),
        };
        return {
            ...nanos,
            currentTimeMillisUnsafe: base.currentTimeMillisUnsafe.bind(base),
            currentTimeMillis: base.currentTimeMillis,
            sleep: base.sleep.bind(base),
            currentTimeNanos: Effect.sync(nanos.currentTimeNanosUnsafe),
            monotonicTimeNanos: Effect.sync(nanos.monotonicTimeNanosUnsafe),
        };
    }).pipe(Layer.effect(Clock.Clock)),
    Layer.succeed(UxpHost, { uxp, fs }),
    Layer.succeed(Logger.LogToStderr, true),
    Path.layer,
    Socket.layerWebSocketConstructorGlobal,
);

const logFailure = <A, X, R>(effect: Effect.Effect<A, X, R>) => effect.pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly<X>), Effect.logError));

// --- [SERVICES] ------------------------------------------------------------------------

class UxpPlugin extends Context.Service<UxpPlugin>()('@rasm/uxp/plugin/UxpPlugin', {
    make: UxpHost.use(({ fs: files }) =>
        Effect.try({
            try: () => files.readFileSync(MANIFEST, 'utf-8'),
            catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString', pathOrDescriptor: MANIFEST, cause }),
        }).pipe(Effect.flatMap(decodeIdentity)),
    ),
}) {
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
    static readonly serve = Effect.fnUntraced(
        function* <R, E, F = never, P = never>({
            layer,
            connect,
            commands = {},
            panels = {},
        }: {
            readonly layer: Layer.Layer<R, E, HostServices | UxpPlugin>;
            readonly connect?: (manifest: UxpPlugin['Service']) => Effect.Effect<never, P, HostServices | UxpPlugin | NoInfer<R>>;
            readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, HostServices | UxpPlugin | NoInfer<R>>>;
            readonly panels?: Record.ReadonlyRecord<string, (root: HTMLElement, fork: <V, X>(work: Effect.Effect<V, X, HostServices | UxpPlugin | NoInfer<R>>) => void) => Effect.Effect<void, F, Scope.Scope | HostServices | UxpPlugin | NoInfer<R>>>;
        }) {
            type Services = HostServices | UxpPlugin | R;
            const [manifest, hostEntrypoints, hostServices] = yield* Effect.all([UxpPlugin.make, decodeEntrypoints(entrypoints), Effect.context<HostServices>().pipe(Effect.map(Context.pick(UxpHost, Path.Path, Socket.WebSocketConstructor, Clock.Clock, Logger.LogToStderr)))]);
            const startup = Layer.effectDiscard(
                Effect.gen(function* () {
                    yield* Stream.runForEach(Stream.fromEventListener<PromiseRejectionEvent>(globalThis, 'unhandledrejection'), ({ reason }) => Effect.logError('unhandled rejection', Cause.die(reason))).pipe(Effect.forkScoped);
                    yield* connect === undefined ? Effect.void : connect(manifest).pipe(logFailure, Effect.forkScoped);
                }),
            );
            const services = startup.pipe(Layer.provideMerge(layer), Layer.provideMerge([Layer.succeed(UxpPlugin, manifest), Layer.provide(OtlpTelemetry.layerFromConfig({ resource: { serviceName: manifest.id } }), FetchHttpClient.layer)]), Layer.provideMerge(Layer.succeedContext(hostServices)));
            const runtime = yield* Effect.acquireRelease(
                Effect.sync(() => ManagedRuntime.make(services)),
                (held) => Effect.promise(() => held.dispose()),
            );
            const runPanel = <X>(effect: Effect.Effect<unknown, X, Services>): Promise<void> => runtime.runPromise(effect.pipe(logFailure, Effect.asVoid));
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
                                                    const runFork = yield* FiberSet.makeRuntime<Services, unknown, never>();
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
            return yield* Effect.never;
        },
        Effect.scoped,
        logFailure,
        Effect.provide(host),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPlugin };
