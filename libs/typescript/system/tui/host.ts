import { OpenTuiHost } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, type CliRendererConfig, createCliRenderer } from '@opentui/core';
import { registerBaseLayoutFallback } from '@opentui/keymap/addons/opentui';
import { createDefaultOpenTuiKeymap } from '@opentui/keymap/opentui';
import { Effect, Layer, Struct } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { type Component, Renderer, type Router, RouterStack, type View } from 'effect/ui';
import { TuiError } from '#/errors';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Pick<OpenTuiHost.MakeHostOptions, 'renderables' | 'clipboard'> & Pick<Parameters<typeof KeyMap.make>[0], 'actions'>;

type RunOptions<V extends View.Elements, RF, Events> = OpenTuiHost.MountOptions<V, RF, Events> & Pick<Options, 'actions'> & { readonly theme?: NonNullable<Parameters<typeof Theme.detect>[1]> | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const layer = <E, R>(renderer: CliRenderer, theme: Effect.Effect<Theme, E, R>, { actions, ...options }: Options = {}) =>
    Layer.mergeAll(Theme.layer(renderer, theme), Layer.effect(Overlay, Overlay.make({ size: { width: renderer.width, height: renderer.height }, focused: () => renderer.currentFocusedRenderable }))).pipe(
        Layer.provideMerge(
            Layer.effect(
                KeyMap,
                Effect.gen(function* () {
                    const keymap = yield* Effect.sync(() => createDefaultOpenTuiKeymap(renderer));
                    yield* Effect.acquireRelease(
                        Effect.sync(() => registerBaseLayoutFallback(keymap)),
                        Effect.sync,
                    );
                    return yield* KeyMap.make({
                        keymap,
                        actions,
                        typing: {
                            get: () => renderer.currentFocusedEditor !== null,
                            subscribe: (onChange) => {
                                renderer.on(CliRenderEvents.FOCUSED_EDITOR, onChange);
                                return () => {
                                    renderer.off(CliRenderEvents.FOCUSED_EDITOR, onChange);
                                };
                            },
                        },
                    });
                }),
            ),
        ),
        Layer.provideMerge(OpenTuiHost.layerFromRenderer(renderer, options)),
        Layer.provideMerge(AtomRegistry.layer),
    );
const open = (config: CliRendererConfig) =>
    Effect.acquireRelease(Effect.tryPromise({ try: () => createCliRenderer(config), catch: TuiError.from({ _tag: 'Unavailable' }, 'terminal') }), (opened) =>
        Effect.when(
            Effect.sync(() => opened.destroy()),
            Effect.sync(() => !opened.isDestroyed),
        ).pipe(Effect.andThen(Effect.promise(() => opened.closed))),
    ).pipe(Effect.map((renderer) => ({ renderer, closed: Effect.promise(() => renderer.closed) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const TuiHost = {
    layer,
    open,
    run: Effect.fn('tui.run')(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { theme, actions, renderer: { renderables, clipboard, ...config } = {}, ...mount }: RunOptions<V, RF, Events> = {},
    ) {
        yield* Effect.annotateCurrentSpan('tui.component', component.definition.name);
        yield* TerminalCapabilities.TerminalCapabilities.pipe(Effect.filterOrFail(Struct.get('canPrompt'), () => TuiError.of({ _tag: 'NotInteractive' }, 'terminal')));
        const { renderer, closed } = yield* open(config);
        yield* Effect.annotateCurrentSpan({ 'tui.terminal': renderer.capabilities?.terminal.name, 'tui.multiplexer': renderer.capabilities?.multiplexer });
        const context = yield* Layer.build(layer(renderer, Theme.detect(renderer, theme), { renderables, clipboard, actions }));
        const provide = Effect.provideContext(context);
        yield* provide(Renderer.mount(component, props, renderer.root, mount));
        yield* provide(Renderer.mount(Overlay.Host, {}, renderer.root));
        yield* closed;
    }, Effect.scoped),
    runStack: <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, RF = never>(
        component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        routes: U,
        { url, load, exit, ...options }: RunOptions<V, RF, Events> & Omit<RouterStack.Options, 'routes'> = {},
    ) => TuiHost.run(component, RouterStack.props(routes), options).pipe(Effect.provide(RouterStack.layer({ routes, url, load, exit }))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
