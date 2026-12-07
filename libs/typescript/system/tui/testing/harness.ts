import type { OpenTuiHost } from '@effect/ui-opentui';
import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import type { ColorScheme } from '@rasm/color/scheme';
import { Effect, Layer, Predicate } from 'effect';
import { type Component, type Router, RouterStack, type View } from 'effect/ui';
import { type Case, type Play, TestHost } from 'effect/ui/testing';
import { TerminalCapabilities } from '#/runtime/capabilities';
import { TuiHost } from '#/runtime/host';
import type { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type HarnessServices = Layer.Success<typeof TestOpenTuiEvents.layer | ReturnType<typeof TestHost.layer>> | TuiHost;

interface LayerOptions {
    readonly budget?: number | undefined;
    readonly logSize?: number | undefined;
    readonly flush?: TestHost.Flush | undefined;
    readonly capabilities?: TerminalCapabilities | undefined;
    readonly appearance?: TuiTokens['appearance'] | undefined;
    readonly scheme?: ColorScheme | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const session = Effect.fnUntraced(function* <Model, Msg, Events, Props, R>(started: Effect.Effect<OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, Play.StepError, R>) {
    const play = yield* started;
    const events = yield* TestOpenTuiEvents.TestOpenTuiEvents;
    const host = yield* TestOpenTuiEvents.TestOpenTuiHost;
    return {
        play,
        root: play.root,
        events,
        host,
        pressKeys: (strokes: readonly (string | { readonly key: string; readonly details?: OpenTuiPlay.KeyDetails | undefined })[]) => Effect.forEach(strokes, (stroke) => (Predicate.isString(stroke) ? play.pressKey(stroke) : play.pressKey(stroke.key, stroke.details)), { discard: true }),
        timeline: () => TestHost.formatTimeline(play.root.log()),
        hasQuit: () => host.actions.some((action) => action._tag === 'Quit'),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const capabilities = TerminalCapabilities.make({ isTty: true, colorDepth: 24, term: 'xterm-256color', appearance: 'dark', columns: 120, rows: 40 });

const layer = ({ budget, logSize, flush, appearance, scheme, ...options }: LayerOptions = {}): Layer.Layer<HarnessServices> =>
    Layer.mergeAll(TestOpenTuiEvents.layer, Layer.succeed(TuiHost, TuiHost.fromCapabilities(options.capabilities ?? capabilities, { appearance, scheme }))).pipe(Layer.provideMerge(TestHost.layer({ budget, logSize, flush })));

const layerWithRouter = ({ router, ...options }: LayerOptions & { readonly router: RouterStack.Options }): Layer.Layer<HarnessServices | Router.Services> => RouterStack.layer(router).pipe(Layer.provideMerge(layer(options)));

const mount = <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>, props: Component.PropsInput<Props, never, RP>) => session(OpenTuiPlay.make(component, props));

const TuiHarness = {
    capabilities,
    layer,
    layerWithRouter,
    mount,
    fromCase: <C extends Case.AnyComponent, R>(testCase: Case.Case<C, R>) => session(OpenTuiPlay.fromCase(testCase)),
    run: <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, A, E, RProg = never, RP = never>(
        { component, props, options }: { readonly component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>; readonly props: Component.PropsInput<Props, never, RP>; readonly options?: LayerOptions | undefined },
        program: (play: Effect.Success<ReturnType<typeof session<Model, Msg, Events, Props, never>>>) => Effect.Effect<A, E, RProg>,
    ): Effect.Effect<A, E | Play.StepError, Exclude<R | RP | RProg, HarnessServices>> => mount(component, props).pipe(Effect.flatMap(program), Effect.scoped, Effect.provide(layer(options))),
    runStack: <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, A, E, RProg = never>(
        {
            component,
            routes,
            options: { url, load, exit, ...settings } = {},
        }: { readonly component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>; readonly routes: U; readonly options?: (LayerOptions & Omit<RouterStack.Options, 'routes'>) | undefined },
        program: (play: Effect.Success<ReturnType<typeof session<Model, Msg, Events, { readonly stack: RouterStack.Stack<U['Type']> }, never>>>) => Effect.Effect<A, E, RProg>,
    ): Effect.Effect<A, E | Play.StepError, Exclude<R | RProg, HarnessServices | Router.Services>> => mount(component, RouterStack.props(routes)).pipe(Effect.flatMap(program), Effect.scoped, Effect.provide(layerWithRouter({ ...settings, router: { routes, url, load, exit } }))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHarness };
