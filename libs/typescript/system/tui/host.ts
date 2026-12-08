import { OpenTuiHost } from '@effect/ui-opentui';
import { type CliRenderer, type CliRendererConfig, createCliRenderer } from '@opentui/core';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, Deferred, Effect, Exit, Layer, Predicate } from 'effect';
import { TerminalCapabilities } from 'effect/cli';
import { AtomRegistry } from 'effect/reactivity';
import { Socket } from 'effect/socket';
import { type Component, Renderer, type Router, RouterStack, type View } from 'effect/ui';
import { TuiError } from '#/errors';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type DevTools = { readonly enabled?: boolean | undefined; readonly server?: string | undefined; readonly size?: number | undefined; readonly maxEntryBytes?: number | undefined; readonly webSocket?: Layer.Layer<Socket.WebSocketConstructor> | undefined };

type RunOptions<V extends View.Elements, RF, Events> = OpenTuiHost.MountOptions<V, RF, Events> &
    NonNullable<Parameters<typeof Theme.detect>[1]> & {
        readonly devTools?: DevTools | undefined;
        readonly telemetry?: (Omit<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target'> & Partial<Pick<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target'>>) | undefined;
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const TuiHost = {
    layer: <E, R>(renderer: CliRenderer, theme: Effect.Effect<Theme, E, R>, options?: Pick<OpenTuiHost.MakeHostOptions, 'renderables' | 'clipboard'>) => Layer.mergeAll(OpenTuiHost.layerFromRenderer(renderer, options), KeyMap.layer(renderer), Theme.layer(renderer, theme)).pipe(Layer.provideMerge(AtomRegistry.layer)),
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
                catch: TuiError.of({ _tag: 'Renderer' }, 'terminal'),
            }),
            (opened) =>
                Effect.when(
                    Effect.sync(() => opened.destroy()),
                    Effect.sync(() => !opened.isDestroyed),
                ).pipe(Effect.andThen(Effect.promise(() => opened.closed))),
        );
        return { renderer, closed: Deferred.await(closed) };
    }),
    devTools: ({ enabled, server, size, maxEntryBytes, webSocket = Socket.layerWebSocketConstructorGlobal }: DevTools = {}) =>
        Effect.gen(function* () {
            const setting =
                enabled ??
                (yield* Config.Boolean('EFFECT_UI_DEVTOOLS').pipe(
                    Config.orElse(() => Config.NonEmptyString('EFFECT_UI_DEVTOOLS')),
                    Config.withDefault(false),
                ));
            return setting === false
                ? Layer.empty
                : (yield* Effect.tryPromise({ try: () => import('@effect/ui-devtools/DevToolsHeadless'), catch: TuiError.of({ _tag: 'DevTools' }, '@effect/ui-devtools/DevToolsHeadless') })).layerWebSocket({ server: Predicate.isString(setting) ? setting : server, size, maxEntryBytes }).pipe(Layer.provide(webSocket));
        }).pipe(Layer.unwrap),
    run: <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { seeds, mode, devTools, telemetry, renderer: { renderables, clipboard, ...config } = {}, ...mount }: RunOptions<V, RF, Events> = {},
    ) =>
        Effect.gen(function* () {
            const { canPrompt } = yield* TerminalCapabilities.TerminalCapabilities;
            yield* Effect.when(TuiError.of({ _tag: 'Interactive' }, 'terminal')(), Effect.succeed(!canPrompt));
            const { renderer, closed } = yield* TuiHost.open(config);
            yield* Effect.annotateCurrentSpan({ 'tui.terminal': renderer.capabilities?.terminal.name, 'tui.multiplexer': renderer.capabilities?.multiplexer });
            const context = yield* Layer.build(TuiHost.layer(renderer, Theme.detect(renderer, { seeds, mode }), { renderables, clipboard }));
            yield* Renderer.mount(component, props, renderer.root, mount).pipe(Effect.provideContext(context));
            yield* closed;
        }).pipe(Effect.scoped, Effect.provide([telemetry === undefined ? Layer.empty : NodeTelemetry.layerFromConfig({ target: 'file', ...telemetry }), TuiHost.devTools(devTools)]), Effect.withSpan('tui.run', { attributes: { 'tui.component': component.definition.name } })),
    runStack: <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, RF = never>(
        component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        routes: U,
        { url, load, exit, ...options }: RunOptions<V, RF, Events> & Omit<RouterStack.Options, 'routes'> = {},
    ) => TuiHost.run(component, RouterStack.props(routes), options).pipe(Effect.provide(RouterStack.layer({ routes, url, load, exit }))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
