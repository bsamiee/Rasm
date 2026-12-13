import { OpenTuiHost } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, type CliRendererConfig, createCliRenderer } from '@opentui/core';
import { registerBaseLayoutFallback } from '@opentui/keymap/addons/opentui';
import { createDefaultOpenTuiKeymap } from '@opentui/keymap/opentui';
import { Deferred, Effect, Exit, Layer, Struct } from 'effect';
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const TuiHost = {
    layer: <E, R>(renderer: CliRenderer, theme: Effect.Effect<Theme, E, R>, { actions, ...options }: Options = {}) =>
        Layer.mergeAll(Theme.layer(renderer, theme), Layer.effect(Overlay, Overlay.make({ size: { width: renderer.width, height: renderer.height }, focused: () => renderer.currentFocusedRenderable }))).pipe(
            Layer.provideMerge(
                Layer.effect(
                    KeyMap,
                    Effect.gen(function* () {
                        const keymap = yield* Effect.sync(() => createDefaultOpenTuiKeymap(renderer));
                        registerBaseLayoutFallback(keymap);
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
        ),
    open: Effect.fnUntraced(function* ({ onDestroy, ...config }: CliRendererConfig) {
        const closed = yield* Deferred.make<void>();
        const renderer = yield* Effect.acquireRelease(
            Effect.tryPromise({
                try: () =>
                    createCliRenderer({
                        ...config,
                        onDestroy: () => {
                            onDestroy?.();
                            Deferred.doneUnsafe(closed, Exit.void);
                        },
                    }),
                catch: TuiError.from({ _tag: 'Unavailable' }, 'terminal'),
            }),
            (opened) =>
                Effect.when(
                    Effect.sync(() => opened.destroy()),
                    Effect.sync(() => !opened.isDestroyed),
                ).pipe(Effect.andThen(Effect.promise(() => opened.closed))),
        );
        return { renderer, closed: Deferred.await(closed) };
    }),
    run: <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { theme, actions, renderer: { renderables, clipboard, ...config } = {}, ...mount }: RunOptions<V, RF, Events> = {},
    ) =>
        Effect.gen(function* () {
            yield* TerminalCapabilities.TerminalCapabilities.pipe(Effect.filterOrFail(Struct.get('canPrompt'), () => TuiError.of({ _tag: 'NotInteractive' }, 'terminal')));
            const { renderer, closed } = yield* TuiHost.open(config);
            yield* Effect.annotateCurrentSpan({ 'tui.terminal': renderer.capabilities?.terminal.name, 'tui.multiplexer': renderer.capabilities?.multiplexer });
            const context = yield* Layer.build(TuiHost.layer(renderer, Theme.detect(renderer, theme), { renderables, clipboard, actions }));
            yield* Renderer.mount(component, props, renderer.root, mount).pipe(Effect.provideContext(context));
            yield* Renderer.mount(Overlay.Host, {}, renderer.root).pipe(Effect.provideContext(context));
            yield* closed;
        }).pipe(Effect.scoped, Effect.withSpan('tui.run', { attributes: { 'tui.component': component.definition.name } })),
    runStack: <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, RF = never>(
        component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        routes: U,
        { url, load, exit, ...options }: RunOptions<V, RF, Events> & Omit<RouterStack.Options, 'routes'> = {},
    ) => TuiHost.run(component, RouterStack.props(routes), options).pipe(Effect.provide(RouterStack.layer({ routes, url, load, exit }))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
