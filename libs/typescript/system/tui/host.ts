import { OpenTuiHost } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, type CliRendererConfig, createCliRenderer } from '@opentui/core';
import { registerBaseLayoutFallback } from '@opentui/keymap/addons/opentui';
import { createDefaultOpenTuiKeymap } from '@opentui/keymap/opentui';
import { Context, Effect, Layer, Stream, Struct } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { type Component, Renderer, type View } from 'effect/ui';
import { TuiError } from '#/errors';
import { eventTarget } from '#/event-target';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = Pick<OpenTuiHost.MakeHostOptions, 'renderables' | 'clipboard'> & Pick<Parameters<typeof TuiKeymap.make>[0], 'bindings' | 'leader'>;

class TuiHost extends Context.Service<TuiHost, CliRenderer>()('@rasm/tui/host/TuiHost') {
    static readonly layerFromRenderer = <E, R>(renderer: CliRenderer, { theme, bindings, leader, ...options }: Options & { readonly theme: Effect.Effect<TuiTheme, E, R> }) =>
        Layer.effectDiscard(Renderer.mount(TuiOverlay.Host, {}, renderer.root)).pipe(
            Layer.provideMerge(Layer.mergeAll(TuiTheme.layer(renderer, theme), TuiOverlay.layer({ size: { width: renderer.width, height: renderer.height }, focused: () => renderer.currentFocusedRenderable }))),
            Layer.provideMerge(
                Layer.unwrap(
                    Effect.gen(function* () {
                        const keymap = yield* Effect.sync(() => createDefaultOpenTuiKeymap(renderer));
                        yield* Effect.acquireRelease(
                            Effect.sync(() => registerBaseLayoutFallback(keymap)),
                            Effect.sync,
                        );
                        return TuiKeymap.layer({
                            keymap,
                            bindings,
                            leader,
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
            Layer.provideMerge(Layer.mergeAll(OpenTuiHost.layerFromRenderer(renderer, options), Layer.succeed(TuiHost, renderer))),
            Layer.provideMerge(AtomRegistry.layer),
        );

    static readonly layer = ({ theme, bindings, leader, renderables, clipboard, ...config }: CliRendererConfig & Options & { readonly theme?: Parameters<typeof TuiTheme.detect>[1] } = {}) =>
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
                return TuiHost.layerFromRenderer(renderer, { theme: TuiTheme.detect(renderer, theme), bindings, leader, renderables, clipboard });
            }),
        );

    static readonly run = Effect.fn('TuiHost.run')(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { theme, bindings, leader, renderer: config, ...mount }: OpenTuiHost.MountOptions<V, RF, Events> & Pick<Options, 'bindings' | 'leader'> & { readonly theme?: Parameters<typeof TuiTheme.detect>[1] } = {},
    ) {
        yield* Effect.annotateCurrentSpan('tui.component', component.definition.name);
        const context = yield* Layer.build(TuiHost.layer({ ...config, theme, bindings, leader }));
        const renderer = Context.get(context, TuiHost);
        yield* Effect.annotateCurrentSpan({ 'tui.terminal': renderer.capabilities?.terminal.name, 'tui.multiplexer': renderer.capabilities?.multiplexer });
        yield* Renderer.mount(component, props, renderer.root, mount).pipe(Effect.provideContext(context));
        yield* Effect.promise(() => renderer.closed);
    }, Effect.scoped);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
