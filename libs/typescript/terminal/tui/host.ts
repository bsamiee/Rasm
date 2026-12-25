import { OpenTuiHost } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, createCliRenderer } from '@opentui/core';
import type { Keymap, KeymapEvent } from '@opentui/keymap';
import { registerBaseLayoutFallback } from '@opentui/keymap/addons/opentui';
import { createDefaultOpenTuiKeymap } from '@opentui/keymap/opentui';
import { Array, Context, Effect, Function, Layer, Stream, Struct } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { type Component, Renderer, type View } from 'effect/ui';
import { TuiCommands } from '#/commands';
import { TuiError } from '#/errors';
import { eventTarget } from '#/event-target';
import { headlessKeymap } from '#/headless-keymap';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { openCommandPalette } from '#/overlays/open-command-palette';
import { TuiToasts } from '#/overlays/toasts';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options extends Omit<Parameters<typeof TuiKeymap.make>[0], 'keymap'> {
    readonly palette?: (NonNullable<Parameters<typeof openCommandPalette>[0]> & { readonly key: string; readonly title: string }) | undefined;
    readonly toasts?: Parameters<typeof TuiToasts.layer>[0];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const surroundings = <T extends object, E extends KeymapEvent>(keymap: Keymap<T, E>, { bindings, leader, palette, toasts }: Options, screen: Parameters<typeof TuiOverlay.layer>[0]) =>
    Array.fromNullishOr(palette)
        .map(({ key, ...texts }) => new TuiCommands({ prefix: 'command-palette', table: { open: { title: texts.title, shortcuts: [key], recorded: false, searchable: false } } }).layer({ open: { run: openCommandPalette(texts) } }))
        .reduce((held, layer) => Layer.provideMerge(layer, held), TuiToasts.layer(toasts).pipe(Layer.provideMerge(TuiOverlay.layer(screen)), Layer.provideMerge(TuiKeymap.layer({ keymap, bindings, leader }))));

class TuiHost extends Context.Service<TuiHost, { readonly renderer: CliRenderer; readonly setTheme: Effect.Success<ReturnType<typeof TuiTheme.attach>> }>()('@rasm/tui/host/TuiHost') {
    static readonly layerRenderer = (
        renderer: CliRenderer,
        { theme, keymap = createDefaultOpenTuiKeymap, renderables, clipboard, ...options }: Options & Pick<OpenTuiHost.MakeHostOptions, 'renderables' | 'clipboard'> & { readonly theme?: Parameters<typeof TuiTheme.attach>[1]; readonly keymap?: typeof createDefaultOpenTuiKeymap | undefined } = {},
    ) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const engine = yield* Effect.sync(() => keymap(renderer));
                const follow = () => {
                    registry.set(TuiKeymap.typing, renderer.currentFocusedEditor !== null);
                };
                yield* Effect.acquireRelease(
                    Effect.sync(() => {
                        renderer.on(CliRenderEvents.FOCUSED_EDITOR, follow);
                        return registerBaseLayoutFallback(engine);
                    }),
                    (detach) =>
                        Effect.sync(() => {
                            renderer.off(CliRenderEvents.FOCUSED_EDITOR, follow);
                            detach();
                        }),
                );
                follow();
                return Layer.effectDiscard(Renderer.mount(TuiOverlay.Root, {}, renderer.root)).pipe(
                    Layer.provideMerge(surroundings(engine, options, { size: { width: renderer.width, height: renderer.height }, focused: () => renderer.currentFocusedRenderable })),
                    Layer.provideMerge(
                        Layer.effect(
                            TuiHost,
                            Effect.map(TuiTheme.attach(renderer, theme), (setTheme) => ({ renderer, setTheme })),
                        ),
                    ),
                );
            }),
        ).pipe(Layer.provideMerge(OpenTuiHost.layerFromRenderer(renderer, { renderables, clipboard })), Layer.provideMerge(AtomRegistry.layer));

    static readonly layer = ({ renderer: { renderables, clipboard, ...config } = {}, ...options }: Omit<NonNullable<Parameters<typeof TuiHost.layerRenderer>[1]>, 'renderables' | 'clipboard'> & { readonly renderer?: OpenTuiHost.LayerConfig | undefined } = {}) =>
        Layer.unwrap(
            Effect.gen(function* () {
                yield* TerminalCapabilities.TerminalCapabilities.pipe(Effect.filterOrFail(Struct.get('canPrompt'), () => TuiError.of({ _tag: 'NotInteractive' }, 'terminal')));
                const renderer = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => createCliRenderer(config), catch: TuiError.from({ _tag: 'Unavailable' }, 'terminal') }), (opened) =>
                    Effect.promise(() => {
                        opened.destroy();
                        return opened.closed;
                    }),
                );
                yield* Effect.forEach(
                    [CliRenderEvents.RENDER_ERROR, CliRenderEvents.HANDLER_ERROR],
                    (event) =>
                        Stream.fromEventListener<{ readonly error: unknown }>(eventTarget(renderer), event).pipe(
                            Stream.runForEach(({ error }) => Effect.logError(error)),
                            Effect.forkScoped({ startImmediately: true }),
                        ),
                    { discard: true },
                );
                return TuiHost.layerRenderer(renderer, { ...options, renderables, clipboard });
            }),
        );

    static readonly layerHeadless = ({ width = 80, height = 24, theme, ...options }: Options & { readonly width?: number | undefined; readonly height?: number | undefined; readonly theme?: TuiTheme | Parameters<typeof TuiTheme.of>[0] } = {}) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                const { keymap, press } = headlessKeymap();
                registry.set(TuiTheme.atom, theme instanceof TuiTheme ? theme : yield* Effect.fromResult(TuiTheme.of(theme)));
                registry.set(TuiKeymap.keyboard, (key) => {
                    registry.set(TuiKeymap.typing, key.editable);
                    return press(key);
                });
                return surroundings(keymap, options, { size: { width, height }, focused: Function.constNull });
            }),
        ).pipe(Layer.provideMerge(AtomRegistry.layer));

    static readonly run = Effect.fn('TuiHost.run')(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { theme, keymap, bindings, leader, palette, toasts, renderer: config, ...mount }: OpenTuiHost.MountOptions<V, RF, Events> & NonNullable<Parameters<typeof TuiHost.layer>[0]> = {},
    ) {
        yield* Effect.annotateCurrentSpan('tui.component', component.definition.name);
        const context = yield* Layer.build(TuiHost.layer({ renderer: config, theme, keymap, bindings, leader, palette, toasts }));
        const { renderer } = Context.get(context, TuiHost);
        yield* Effect.annotateCurrentSpan({ 'tui.terminal': renderer.capabilities?.terminal.name, 'tui.multiplexer': renderer.capabilities?.multiplexer });
        yield* Renderer.mount(component, props, renderer.root, mount).pipe(Effect.provideContext(context));
        yield* Effect.promise(() => renderer.closed);
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
