import { OpenTui, OpenTuiCommand, OpenTuiHost } from '@effect/ui-opentui';
import { type CliRenderer, type CliRendererFrameDroppedEvent, CliRenderEvents, createCliRenderer, type Renderable } from '@opentui/core';
import type { Keymap, KeymapEvent } from '@opentui/keymap';
import { registerBaseLayoutFallback } from '@opentui/keymap/addons/opentui';
import { createDefaultOpenTuiKeymap } from '@opentui/keymap/opentui';
import { createTestKeymap } from '@opentui/keymap/testing';
import { Array, Context, Effect, FiberSet, Function, Layer, Queue, Stream, String, Struct } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { type Component, Renderer, type View } from 'effect/ui';
import { TuiCommands } from '#/commands';
import { TuiError } from '#/errors';
import { Keyboard } from '#/keyboard';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { openCommandPalette } from '#/overlays/open-command-palette';
import { TuiToasts } from '#/overlays/toasts';
import { renderables } from '#/renderables';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Omit<Parameters<typeof Keyboard.make>[0], 'keymap'> & {
    readonly palette?: (NonNullable<Parameters<typeof openCommandPalette>[0]> & { readonly key: string; readonly title: string }) | undefined;
    readonly quit?: { readonly title: string } | undefined;
    readonly toasts?: Parameters<typeof TuiToasts.layer>[0];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const serviceLayers = <T extends object, E extends KeymapEvent>(keymap: Keymap<T, E>, { palette, quit = { title: 'Quit' }, toasts, ...keys }: Options, { size, focused }: { readonly size: Parameters<typeof TuiScreen.layer>[0]; readonly focused: () => Renderable | null }) =>
    Layer.mergeAll(
        new TuiCommands({ prefix: 'application', table: { quit: { ...quit, shortcuts: ['ctrl+c'], recorded: false } } }).layer({ quit: { run: OpenTui.Host.useSync((host) => host.quit()) } }).pipe(Layer.provide(Layer.succeed(Keyboard.Scope, Infinity))),
        ...Array.fromNullishOr(palette).map(({ key, ...texts }) => new TuiCommands({ prefix: 'command-palette', table: { open: { title: texts.title, shortcuts: [key], recorded: false, searchable: false } } }).layer({ open: { run: openCommandPalette(texts) } })),
    ).pipe(Layer.provideMerge(TuiToasts.layer(toasts)), Layer.provideMerge(TuiOverlay.layer(focused)), Layer.provideMerge(TuiScreen.layer(size)), Layer.provideMerge(Layer.effect(TuiKeymap, Keyboard.make({ ...keys, keymap }))));

const copySelection = (renderer: CliRenderer) =>
    Layer.effectDiscard(
        Effect.gen(function* () {
            const { register } = yield* TuiKeymap;
            const fork = yield* FiberSet.makeRuntime<OpenTui.Host>();
            const copy = () => {
                const text = renderer.getSelection()?.getSelectedText() ?? '';
                Array.filter([text], String.isNonEmpty).forEach((selected) => {
                    renderer.clearSelection();
                    fork(OpenTuiCommand.WriteClipboardText.make({ text: selected }).effect);
                });
                return text !== '';
            };
            yield* Effect.acquireRelease(
                Effect.sync(() => register({ scope: Infinity, priority: 'override', shortcuts: [{ on: { key: 'ctrl+c' }, run: copy }] })),
                (detach) => Effect.sync(detach),
            );
        }),
    );

class TuiHost extends Context.Service<TuiHost, { readonly renderer: CliRenderer; readonly setTheme: Effect.Success<ReturnType<typeof TuiTheme.attach>>['setTheme'] }>()('@rasm/tui/host/TuiHost') {
    static readonly layerRenderer = (
        renderer: CliRenderer,
        { theme, keymap = createDefaultOpenTuiKeymap, renderables: custom, clipboard, ...options }: Options & Pick<OpenTuiHost.MakeHostOptions, 'renderables' | 'clipboard'> & { readonly theme?: Parameters<typeof TuiTheme.attach>[1]; readonly keymap?: typeof createDefaultOpenTuiKeymap | undefined } = {},
    ) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const engine = yield* Effect.sync(() => keymap(renderer));
                const updateTyping = Effect.sync(() => registry.set(Keyboard.isTyping, renderer.currentFocusedEditor !== null));
                yield* Effect.acquireRelease(
                    Effect.sync(() => registerBaseLayoutFallback(engine)),
                    (detach) => Effect.sync(detach),
                );
                yield* updateTyping;
                const { refresh, setTheme } = yield* TuiTheme.attach(renderer, theme);
                const on = <A>(events: readonly CliRenderEvents[], handle: (payload: A) => Effect.Effect<void>) =>
                    Effect.forEach(
                        events,
                        (event) =>
                            Stream.callback<Effect.Effect<void>>((queue) => {
                                const report = (payload: A) => {
                                    Queue.offerUnsafe(queue, handle(payload));
                                };
                                return Effect.acquireRelease(
                                    Effect.sync(() => renderer.on(event, report)),
                                    () => Effect.sync(() => renderer.off(event, report)),
                                );
                            }).pipe(Stream.runForEach(Function.identity), Effect.forkScoped({ startImmediately: true })),
                        { discard: true },
                    );
                yield* on([CliRenderEvents.FOCUSED_EDITOR], () => updateTyping);
                yield* on([CliRenderEvents.THEME_MODE, CliRenderEvents.PALETTE, CliRenderEvents.CAPABILITIES], () => refresh);
                yield* on([CliRenderEvents.RENDER_ERROR, CliRenderEvents.HANDLER_ERROR], ({ error }: { readonly error: unknown }) => Effect.logError(error));
                yield* on([CliRenderEvents.FRAME_DROPPED], (frame: CliRendererFrameDroppedEvent) => Effect.logWarning('frame dropped').pipe(Effect.annotateLogs({ ...frame })));
                return Layer.merge(Layer.effectDiscard(Renderer.mount(TuiOverlay.Root, {}, renderer.root)), copySelection(renderer)).pipe(
                    Layer.provideMerge(serviceLayers(engine, options, { size: { width: renderer.width, height: renderer.height }, focused: () => renderer.currentFocusedRenderable })),
                    Layer.provideMerge(Layer.succeed(TuiHost, { renderer, setTheme })),
                    Layer.provideMerge(OpenTuiHost.layerFromRenderer(renderer, { renderables: { ...renderables(registry), ...custom }, clipboard })),
                );
            }),
        ).pipe(Layer.provideMerge(AtomRegistry.layer));

    static readonly layer = ({ renderer: { renderables: custom, clipboard, ...config } = {}, ...options }: Omit<NonNullable<Parameters<typeof TuiHost.layerRenderer>[1]>, 'renderables' | 'clipboard'> & { readonly renderer?: OpenTuiHost.LayerConfig | undefined } = {}) =>
        Layer.unwrap(
            Effect.gen(function* () {
                yield* TerminalCapabilities.TerminalCapabilities.pipe(Effect.filterOrFail(Struct.get('canPrompt'), () => TuiError.of({ _tag: 'NotInteractive' }, 'terminal')));
                const renderer = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => createCliRenderer({ exitOnCtrlC: false, ...config }), catch: TuiError.from({ _tag: 'Unavailable' }, 'terminal') }), (opened) =>
                    Effect.promise(() => {
                        opened.destroy();
                        return opened.closed;
                    }),
                );
                return TuiHost.layerRenderer(renderer, { ...options, renderables: custom, clipboard });
            }),
        );

    static readonly layerHeadless = ({ width = 80, height = 24, theme, ...options }: Options & { readonly width?: number | undefined; readonly height?: number | undefined; readonly theme?: Parameters<typeof TuiTheme.layer>[0] } = {}) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const { keymap, host } = yield* Effect.acquireRelease(
                    Effect.sync(() => createTestKeymap({ defaultKeys: true, metadata: { primaryModifier: 'ctrl' } })),
                    (opened) => Effect.sync(() => opened.cleanup()),
                );
                registry.set(Keyboard.press, (key) => {
                    registry.set(Keyboard.isTyping, key.editable);
                    return host.press(key.key, key).defaultPrevented;
                });
                return serviceLayers(keymap, options, { size: { width, height }, focused: Function.constNull });
            }),
        ).pipe(Layer.provideMerge(TuiTheme.layer(theme)), Layer.provideMerge(AtomRegistry.layer));

    static readonly run = Effect.fn('TuiHost.run')(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { onEmit, fallback, query, head, ...options }: OpenTuiHost.MountOptions<V, RF, Events> & NonNullable<Parameters<typeof TuiHost.layer>[0]> = {},
    ) {
        yield* Effect.annotateCurrentSpan('tui.component', component.definition.name);
        const context = yield* Layer.build(TuiHost.layer(options));
        const { renderer } = Context.get(context, TuiHost);
        yield* Effect.annotateCurrentSpan({ 'tui.terminal': renderer.capabilities?.terminal.name, 'tui.multiplexer': renderer.capabilities?.multiplexer });
        yield* Renderer.mount(component, props, renderer.root, { onEmit, fallback, query, head }).pipe(Effect.provideContext(context));
        yield* Effect.promise(() => renderer.closed);
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
