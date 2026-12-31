import { ObjectModelError } from '@rasm/object-model/errors';
import { hostEvents } from '@rasm/object-model/host-events';
import { HostObject } from '@rasm/object-model/host-object';
import type { entrypoints, MenuItem, UxpCommandEvent } from 'adobe:uxp';
import { Array, Cause, Context, Effect, Fiber, FiberMap, FiberSet, FileSystem, Filter, Layer, ManagedRuntime, Option, Predicate, Record, Schema, Scope, Stream, Struct } from 'effect';
import { UxpHost } from '#/host';
import { UxpManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const VISIBILITY = { uxpshowpanel: true, uxphidepanel: false };

// --- [TYPES] ---------------------------------------------------------------------------

type Host = Layer.Success<typeof UxpHost.layer> | UxpPlugin;

interface MenuEntry<E, R> extends Readonly<Required<Pick<MenuItem, 'id' | 'label'>>> {
    readonly enabled?: MenuItem['enabled'];
    readonly checked?: MenuItem['checked'];
    readonly run?: Effect.Effect<void, E, R> | undefined;
    readonly submenu?: readonly MenuEntry<E, R>[] | undefined;
}

interface Panel<E, R> {
    readonly show: (root: HTMLElement) => Effect.Effect<void, E, R | Scope.Scope>;
    readonly menu?: readonly (MenuEntry<E, R> | '-')[] | undefined;
}

class UxpPlugin extends Context.Service<UxpPlugin, typeof UxpManifest.Identity.Type>()('@rasm/uxp/plugin/UxpPlugin') {
    static readonly theme = Stream.unwrap(
        Effect.gen(function* () {
            const { theme } = yield* decodeThemeDocument(document);
            const current = Effect.try({ try: (): unknown => theme.getCurrent(), catch: ObjectModelError.refused('current theme') });
            const updates = hostEvents<readonly [unknown]>('theme updates', { add: theme.onUpdated.addListener.bind(theme.onUpdated), remove: theme.onUpdated.removeListener.bind(theme.onUpdated) }).pipe(Stream.map(Array.headNonEmpty));
            return current.pipe(Stream.fromEffect, Stream.concat(updates));
        }),
    ).pipe(Stream.mapEffect((theme) => decodeTheme(theme)));

    static readonly visible = Stream.merge(Stream.succeed(true), Stream.suspend(() => Stream.fromEventListener<UxpCommandEvent>(document, 'uxpcommand')).pipe(Stream.filterMap(Filter.fromPredicateOption(({ commandId }: UxpCommandEvent) => Record.get<string, boolean>(VISIBILITY, commandId))))).pipe(Stream.changes);

    static readonly installed = UxpHost.use(({ uxp }) => decodePluginManager(uxp)).pipe(
        Effect.flatMap(({ pluginManager }) => Effect.forEach(pluginManager.plugins, (plugin) => decodeInstalled(plugin))),
        Effect.map(
            Array.map((plugin) => {
                const call = (id: string, run: () => unknown) => Effect.tryPromise({ try: () => Promise.resolve(run()), catch: ObjectModelError.refused(`${id} of ${plugin.id}`) });
                return {
                    ...Struct.pick(plugin, ['id', 'name', 'version', 'enabled', 'manifest']),
                    showPanel: (id: string) =>
                        call(id, () => plugin.showPanel(id)).pipe(
                            Effect.filterOrFail(Predicate.not(Predicate.isString), (message) => ObjectModelError.refused(`${id} of ${plugin.id}`)(message)),
                            Effect.asVoid,
                        ),
                    invokeCommand: (id: string, ...args: readonly unknown[]) => Effect.asVoid(call(id, () => plugin.invokeCommand(id, ...args))),
                };
            }),
        ),
    );

    static readonly makeRuntime = <R = never>() =>
        Effect.map(FiberSet.makeRuntime<R>(), (run) => <A, E>(work: Effect.Effect<A, E, R>): void => {
            run(Effect.ignoreCause(logFailure(work)));
        });

    static readonly serve = Effect.fnUntraced(
        function* <S, E, F = never>(
            layer: Layer.Layer<S, E, Host>,
            {
                commands = {},
                panels = {},
            }: {
                readonly commands?: Record.ReadonlyRecord<string, Effect.Effect<void, F, NoInfer<S> | Host> | ((...args: readonly unknown[]) => Effect.Effect<void, F, NoInfer<S> | Host>)> | undefined;
                readonly panels?: Record.ReadonlyRecord<string, Panel<F, NoInfer<S> | Host> | Panel<F, NoInfer<S> | Host>['show']> | undefined;
            } = {},
        ) {
            const { uxp } = yield* UxpHost;
            const host = yield* Effect.context<Layer.Success<typeof UxpHost.layer>>();
            yield* Stream.merge(
                Stream.map(Stream.fromEventListener<PromiseRejectionEvent>(globalThis, 'unhandledrejection'), Struct.get('reason')),
                Stream.map(Stream.fromEventListener<ErrorEvent>(globalThis, 'error'), ({ error, message }): unknown => error ?? message),
            ).pipe(
                Stream.runForEach((reason) => Effect.logError('uncaught in the plug-in', Cause.die(reason))),
                Effect.forkScoped({ startImmediately: true }),
            );
            const runtime = yield* Effect.acquireRelease(
                Effect.sync(() => layer.pipe(Layer.provideMerge(UxpPlugin.layer), Layer.tapCause(Effect.logError), Layer.provideMerge(Layer.succeedContext(host)), ManagedRuntime.make)),
                Struct.get('disposeEffect'),
            );
            const running = yield* FiberMap.make<string, void, F>().pipe(Scope.provide(runtime.scope));
            const start = (id: string, work: Effect.Effect<void, F, S | Host>) => Effect.andThen(FiberMap.remove(running, id), FiberMap.run(running, id, logFailure(work), { startImmediately: false }));
            const run = (id: string, work: Effect.Effect<void, F, S | Host>) => runtime.runPromise(Effect.flatMap(start(id, work), Fiber.join));
            const stop = (id: string) => () => runtime.runPromise(FiberMap.remove(running, id));
            const mount = Effect.fnUntraced(function* (element: HTMLElement, show: Panel<F, S | Host>['show']) {
                const { host: application } = yield* UxpPlugin;
                yield* Stream.runForEach(UxpPlugin.theme, (theme) => Effect.sync(() => Object.assign(element.style, { color: UxpManifest.foregroundColor(application.app, theme) }))).pipe(logFailure, Effect.forkScoped);
                yield* show(element);
                return yield* Effect.never;
            }, Effect.scoped);
            const setup = {
                plugin: { create: () => runtime.runPromise(Effect.void) },
                commands: Record.map(commands, (command, id) => ({ run: (...args: readonly unknown[]) => run(id, Predicate.isFunction(command) ? command(...args) : command), cancel: stop(id) })),
                panels: Record.map(panels, (panel, id) => {
                    const { show, menu = [] } = Predicate.isFunction(panel) ? { show: panel } : panel;
                    const items = Record.fromEntries(menu.filter((item) => item !== '-').flatMap((item) => listWork(item)));
                    return {
                        show: (root?: unknown) =>
                            decodeElement(root).pipe(
                                Effect.flatMap((element) => start(id, mount(element, show))),
                                logFailure,
                                Effect.asVoid,
                                runtime.runPromise,
                            ),
                        hide: stop(id),
                        menuItems: menu.map((item) => (item === '-' ? item : describeItem(item))),
                        invokeMenu: (itemId: string) => Option.match(Record.get(items, itemId), { onNone: () => Promise.resolve(), onSome: (work) => run(`${id}/${itemId}`, work) }),
                    };
                }),
            } satisfies Pick<Parameters<typeof entrypoints.setup>[0], 'plugin' | 'commands' | 'panels'>;
            yield* Effect.sync(() => {
                Reflect.apply(uxp.entrypoints.setup, uxp.entrypoints, [setup]);
            });
            return yield* Effect.never;
        },
        Effect.scoped,
        <A, X, R>(effect: Effect.Effect<A, X, R>) => logFailure(effect),
        Effect.provide(UxpHost.layer),
    );

    static readonly layer = FileSystem.FileSystem.use((files) => files.readFileString(`plugin:/${UxpManifest.file}`)).pipe(
        Effect.flatMap((text) => decodeIdentity(text)),
        Layer.effect(UxpPlugin),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const logFailure = <A, X, R>(effect: Effect.Effect<A, X, R>) => Effect.tapCauseIf(effect, Predicate.not(Cause.hasInterruptsOnly<X>), Effect.logError);

const describeItem = <E, R>({ run: _, submenu, enabled = true, checked = false, ...item }: MenuEntry<E, R>): MenuItem => ({ ...item, enabled, checked, ...(submenu !== undefined && { submenu: submenu.map((nested) => describeItem(nested)) }) });
const listWork = <E, R>({ id, run, submenu = [] }: MenuEntry<E, R>): readonly (readonly [string, Effect.Effect<void, E, R>])[] => [...Array.map(Array.fromNullishOr(run), (work) => [id, work] as const), ...submenu.flatMap((item) => listWork(item))];

const decodeElement = Schema.decodeUnknownEffect(Schema.declare((value): value is HTMLElement => value instanceof HTMLElement));
const decodeIdentity = Schema.decodeEffect(UxpManifest.Identity);
const decodeInstalled = Schema.decodeUnknownEffect(HostObject({ id: Schema.String, name: Schema.String, version: Schema.String, enabled: Schema.Boolean, manifest: Schema.Unknown, showPanel: HostObject.Callable, invokeCommand: HostObject.Callable }));
const decodePluginManager = Schema.decodeUnknownEffect(HostObject({ pluginManager: HostObject({ plugins: Schema.declare((value): value is Iterable<unknown> => Predicate.isIterable(value)) }) }));
const decodeTheme = Schema.decodeUnknownEffect(UxpManifest.Theme);
const decodeThemeDocument = Schema.decodeUnknownEffect(Schema.Struct({ theme: HostObject({ getCurrent: HostObject.Callable, onUpdated: HostObject(Struct.Record(['addListener', 'removeListener'], HostObject.Callable)) }) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPlugin };
