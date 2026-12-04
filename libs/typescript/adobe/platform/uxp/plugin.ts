import 'core-js/modules/web.url.can-parse.js';
import type { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encoding.es5';
import { HostError } from '@rasm/object-model/host-error';
import { HostObject } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import { Peer } from '@rasm/rpc/peer';
import { layer } from '@rasm/telemetry/otlp';
import fs from 'adobe:fs';
import uxp, { entrypoints, type File } from 'adobe:uxp';
import { formatHex8 } from 'culori/fn';
import { Array, Cache, Cause, Clock, Context, Duration, Effect, Exit, Fiber, FiberHandle, FiberSet, Function, flow, Inspectable, Layer, Logger, ManagedRuntime, Option, Path, PlatformError, Predicate, Queue, Record, Schema, SchemaGetter, Scope, ScopedRef, Stream, Struct } from 'effect';
import { FetchHttpClient, Url } from 'effect/http';
import { Rpc, type RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { imageSize } from 'image-size';
import { UxpManifest } from '#/manifest.shared';
import { Dialogs, UxpPeer } from '#/requests.shared';

// --- [TYPES] ---------------------------------------------------------------------------

type Panel<F> = (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, UxpHost | UxpPlugin>) => void) => Effect.Effect<void, F, Scope.Scope | UxpHost | UxpPlugin>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = `plugin:/${UxpManifest.file}`;
const BUNDLE = /(?<=\.app)(?:\/.*)?$|(?<=[^/])$/u;
const RENDERED = 'rendered.png';

// --- [MODELS] --------------------------------------------------------------------------

const Thrown = Schema.Struct({ message: Schema.Unknown });
const ImageSize = Schema.Struct({ width: Schema.Int, height: Schema.Int });
const Entrypoints = Schema.Struct({ setup: HostObject.Callable });
const ThemeDocument = Schema.Struct({ theme: HostObject({ getCurrent: HostObject.Callable, onUpdated: Schema.Struct({ addListener: HostObject.Callable, removeListener: HostObject.Callable }) }) });
const GlobalRequire = Schema.Struct({ require: HostObject.Callable });
const HostInfo = Schema.Struct({ applicationPath: Schema.NonEmptyString });
const WebSocketUrl = Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'ws:' || protocol === 'wss:'));

// --- [SERVICES] ------------------------------------------------------------------------

class UxpHost extends Context.Service<UxpHost, { readonly uxp: typeof uxp; readonly fs: typeof fs }>()('@rasm/uxp/plugin/UxpHost') {
    static readonly Entry = Schema.Struct({ isEntry: Schema.Literal(true), url: Schema.Union([Schema.String, Schema.URL]) });
    static readonly Collection = Schema.Struct({ length: Schema.Int });
    static readonly Missing = Schema.Literal(-2);
    static readonly Application = UxpHost.Entry.mapFields(
        Struct.assign({
            url: Schema.Union([Schema.URLFromString, Schema.URL]).pipe(Schema.decode({ decode: SchemaGetter.transform((url: URL) => Url.setPathname(url, url.pathname.replace(BUNDLE, '/'))), encode: SchemaGetter.passthrough() })),
        }),
    );
    static readonly layer = (modules: UxpHost['Service']) =>
        Layer.mergeAll(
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
            Layer.succeed(UxpHost)(modules),
            Layer.succeed(Logger.LogToStderr)(true),
            Path.layer,
            Socket.layerWebSocketConstructorGlobal,
        );
    static readonly toHostError = (url: string) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const prepare: unknown = Reflect.get(Error, 'prepareStackTrace');
                const lines = new WeakMap<object, number>();
                Error.prepareStackTrace = (error, frames: readonly (NodeJS.CallSite & { readonly toString: () => string })[]) => {
                    const line = frames.find((frame) => frame.getScriptNameOrSourceURL() === url)?.getLineNumber();
                    if (Predicate.isNumber(line)) {
                        lines.set(error, line);
                    }
                    return Schema.is(HostObject.Callable)(prepare) ? prepare(error, frames) : [String(error), ...frames.map((frame) => `    at ${frame.toString()}`)].join('\n');
                };
                return { prepare, lines };
            }),
            ({ prepare }) => Effect.sync(() => Reflect.set(Error, 'prepareStackTrace', prepare)),
        ).pipe(
            Effect.map(({ lines }) => (cause: unknown): HostError => {
                const line = Predicate.hasProperty(cause, 'stack') && Predicate.isString(cause.stack) ? Option.fromUndefinedOr(lines.get(cause)) : Option.none();
                return HostError.thrown(Inspectable.toStringUnknown(Option.match(Schema.decodeUnknownOption(Thrown)(cause), { onNone: () => cause, onSome: Struct.get('message') }), 0), line)(cause);
            }),
        );
    static readonly require = <S extends Schema.Top>(module: string, schema: S) => {
        const refused = HostError.refused(`require('${module}')`);
        return Effect.suspend(() => Schema.decodeUnknownEffect(GlobalRequire)(globalThis)).pipe(
            Effect.mapError(refused),
            Effect.flatMap(({ require: resolved }) => Effect.try({ try: (): unknown => resolved(module), catch: refused })),
            Effect.flatMap((loaded) => Schema.decodeUnknownEffect(schema)(loaded)),
        );
    };
    static readonly listen = <Args extends readonly unknown[]>(subject: string, { add, remove }: Record.ReadonlyRecord<'add' | 'remove', (listener: (...args: Args) => void) => unknown>) => {
        const refused = HostError.refused(subject);
        return Stream.callback<Args, HostError>((queue) => {
            const listener = (...args: Args): void => {
                Queue.offerUnsafe(queue, args);
            };
            return Effect.acquireRelease(Effect.tryPromise({ try: () => Promise.resolve(add(listener)), catch: refused }), () => Effect.orDie(Effect.tryPromise({ try: () => Promise.resolve(remove(listener)), catch: refused })));
        });
    };
    static readonly application = UxpHost.use(({ uxp: modules }) => Schema.decodeUnknownEffect(HostInfo)(modules.host)).pipe(Effect.flatMap(({ applicationPath }) => Path.Path.use((path) => path.toFileUrl(`${applicationPath}/`))));
    static readonly evaluate = Effect.fnUntraced(function* (scope: Record.ReadonlyRecord<string, unknown>, code: string) {
        const url = `body-${yield* Clock.currentTimeNanos}.js`;
        const toHostError = yield* UxpHost.toHostError(url);
        const body = yield* Effect.try({
            try: (): unknown => new globalThis.Function(`{ ${Record.keys(scope).join(', ')} }`, 'return eval(arguments[1])')(scope, `${code}\n//# sourceURL=${url}`),
            catch: toHostError,
        }).pipe(Effect.filterOrFail(Predicate.isFunction, (value) => new Cause.IllegalArgumentError(`code evaluates to ${typeof value}, not a body function`)));
        return {
            ran: Effect.try({ try: (): unknown => body(), catch: toHostError }),
            settled: (value: unknown) => Effect.tryPromise({ try: (): Promise<unknown> => Promise.resolve(value), catch: toHostError }),
        };
    });
    static readonly execute = Effect.fnUntraced(function* <E = never, R = never>(held: Containment, code: string, step: (call: Effect.Effect<unknown, HostError>) => Effect.Effect<unknown, HostError | E, R> = Function.identity) {
        const { ran, settled } = yield* UxpHost.evaluate(
            {
                resolve: flow(
                    Schema.decodeEffect(Specifier.FromString),
                    Effect.flatMap((specifier) => held.resolve(specifier)),
                    Effect.runSync,
                ),
            },
            code,
        );
        const result = yield* settled(yield* step(ran));
        return Option.fromUndefinedOr(yield* Effect.try({ try: () => encode(result, { describe: (object) => Option.getOrUndefined(Option.flatMap(held.reference(object), Schema.encodeOption(Specifier.Reference))) }), catch: HostError.refused('result') }));
    }, Effect.scoped);
    static readonly renderFile = Effect.fnUntraced(function* <E, R>(write: (file: File) => Effect.Effect<void, E, R>) {
        const { uxp: host, fs: files } = yield* UxpHost;
        const folder = yield* Effect.tryPromise({ try: () => host.storage.localFileSystem.getTemporaryFolder(), catch: HostError.refused('temporary folder') });
        const file = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => folder.createFile(RENDERED, { overwrite: true }), catch: HostError.refused(`${RENDERED} in ${folder.nativePath}`) }), (entry) =>
            Effect.try({ try: () => files.lstatSync(entry.nativePath), catch: HostError.refused(`stat of ${entry.nativePath}`) }).pipe(
                Effect.andThen(Effect.tryPromise({ try: () => entry.delete(), catch: HostError.refused(`delete of ${entry.nativePath}`) })),
                Effect.catchIf((error) => Schema.is(UxpHost.Missing)(error.cause), Function.constant(Effect.void)),
                Effect.orDie,
            ),
        );
        yield* write(file);
        const image = yield* Effect.try({ try: () => new Uint8Array(files.readFileSync(file.nativePath)), catch: HostError.refused(`read of ${file.nativePath}`) });
        const size = yield* Effect.try({ try: () => imageSize(image), catch: HostError.refused(`image size of ${file.nativePath}`) });
        return { image, ...(yield* Schema.decodeEffect(ImageSize)(size)) };
    }, Effect.scoped);
    static readonly restore = (target: object, saved: Record.ReadonlyRecord<string, unknown>) => Effect.validate(Record.toEntries(saved), ([key, value]) => Effect.try({ try: () => Object.assign(target, { [key]: value }), catch: HostError.refused(`restore of ${key}`) }), { discard: true }).pipe(Effect.orDie);
    static readonly preserve = <T extends object>(target: T, replacements: Partial<T>, keys: readonly string[] = Struct.keys(replacements)) => {
        const refused = HostError.refused(`preferences ${keys.join(', ')}`);
        return Effect.acquireRelease(Effect.try({ try: () => Record.fromIterableWith(keys, (key): readonly [string, unknown] => [key, Reflect.get(target, key)]), catch: refused }), (saved) => UxpHost.restore(target, saved)).pipe(
            Effect.tap(Effect.try({ try: () => Object.assign(target, replacements), catch: refused })),
        );
    };
}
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
        const suppressed = Layer.effect(Dialogs)(
            Effect.map(Effect.context<RD>(), (services) => {
                const held = Effect.updateContext(dialogs, (scope: Context.Context<Scope.Scope>) => Context.merge(services, scope));
                return (request) => Effect.scoped(Effect.andThen(held, request));
            }),
        );
        const url = UxpPlugin.use(({ id, requiredPermissions: { network } }) =>
            Effect.fromOption(
                Array.findFirst(Array.ensure(network?.domains ?? []), (domain) => Schema.decodeOption(WebSocketUrl)(domain)),
                () => new Cause.NoSuchElementError(`${id} manifest: requiredPermissions.network.domains lists no WebSocket URL`),
            ),
        );
        const served = UxpPeer.Rpcs.merge(group.middleware(Dialogs));
        const servedHandlers = Layer.mergeAll(handlers, suppressed, UxpPeer.Rpcs.toLayer({ events: () => Rpc.fork(events) }));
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
    yield* Stream.runForEach(UxpPlugin.theme, (theme) => Effect.sync(() => Object.assign(root.style, { color: formatHex8(UxpManifest.fills[host.app][theme]) })));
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

export { UxpHost, UxpPlugin };
