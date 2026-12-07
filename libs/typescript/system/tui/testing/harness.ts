import type { OpenTui, OpenTuiHost } from '@effect/ui-opentui';
import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import type { ColorScheme } from '@rasm/color/scheme';
import { Effect, Layer, Predicate } from 'effect';
import { type Component, type Renderer, type Router, RouterStack, type View } from 'effect/ui';
import { type Case, type Play, TestHost } from 'effect/ui/testing';
import { TuiHost } from '#/runtime/host';
import type { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyStroke = string | { readonly key: string; readonly details?: OpenTuiPlay.KeyDetails | undefined };
type HarnessServices = TestHost.TestHost | Renderer.Renderer | TestOpenTuiEvents.TestOpenTuiEvents | TestOpenTuiEvents.TestOpenTuiHost | OpenTui.Host | Layer.Success<ReturnType<typeof TuiHost.layer>>;

interface LayerOptions {
    readonly budget?: number | undefined;
    readonly logSize?: number | undefined;
    readonly flush?: TestHost.Flush | undefined;
    readonly capabilities?: (typeof TuiHost.Capabilities)['Type'] | undefined;
    readonly appearance?: (typeof TuiTokens.Appearance)['Type'] | undefined;
    readonly scheme?: ColorScheme | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_CAPABILITIES: (typeof TuiHost.Capabilities)['Type'] = TuiHost.Capabilities.make({ isTty: true, noColor: false, colorDepth: 'truecolor', term: 'xterm-256color', appearance: 'dark', columns: 120, rows: 40 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSession = Effect.fnUntraced(function* <Model, Msg, Events, Props, R>(playEffect: Effect.Effect<OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, Play.StepError, R>) {
    const play = yield* playEffect;
    const events = yield* TestOpenTuiEvents.TestOpenTuiEvents;
    const host = yield* TestOpenTuiEvents.TestOpenTuiHost;
    return {
        play,
        root: play.root,
        events,
        host,
        pressKeys: (strokes: readonly KeyStroke[]) => Effect.forEach(strokes, (stroke) => (Predicate.isString(stroke) ? play.pressKey(stroke) : play.pressKey(stroke.key, stroke.details)), { discard: true }),
        timeline: () => TestHost.formatTimeline(play.root.log()),
        hasQuit: () => host.actions.some((action) => action._tag === 'Quit'),
    };
});

const mount = <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>, props: Component.PropsInput<Props, never, RP>) => toSession(OpenTuiPlay.make(component, props));

const fromCase = <C extends Case.AnyComponent, R>(testCase: Case.Case<C, R>) => toSession(OpenTuiPlay.fromCase(testCase));

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = (options: LayerOptions = {}): Layer.Layer<HarnessServices> =>
    Layer.mergeAll(TestOpenTuiEvents.layer, TuiHost.layer(options.capabilities ?? DEFAULT_CAPABILITIES, options.appearance, options.scheme)).pipe(Layer.provideMerge(TestHost.layer({ budget: options.budget, logSize: options.logSize, flush: options.flush })));

const layerWithRouter = (options: LayerOptions & { readonly router: RouterStack.Options }): Layer.Layer<HarnessServices | Router.Services> => RouterStack.layer(options.router).pipe(Layer.provideMerge(layer(options)));

const run = <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, A, E, RProg = never, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
    program: (session: Effect.Success<ReturnType<typeof mount<Name, Props, Model, Msg, Events, R, V, L, RP>>>) => Effect.Effect<A, E, RProg>,
    options: LayerOptions = {},
): Effect.Effect<A, E | Play.StepError, Exclude<R | RP | RProg, HarnessServices>> => mount(component, props).pipe(Effect.flatMap(program), Effect.scoped, Effect.provide(layer(options)));

const runStack = <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, A, E, RProg = never>(
    component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    routes: U,
    program: (session: Effect.Success<ReturnType<typeof mount<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L, Router.Router>>>) => Effect.Effect<A, E, RProg>,
    options: LayerOptions & Omit<RouterStack.Options, 'routes'> = {},
): Effect.Effect<A, E | Play.StepError, Exclude<R | RProg, HarnessServices | Router.Services>> => {
    const { url, load, exit, ...layerOptions } = options;
    return mount(component, RouterStack.props(routes)).pipe(Effect.flatMap(program), Effect.scoped, Effect.provide(layerWithRouter({ ...layerOptions, router: { routes, url, load, exit } })));
};

const TuiHarness = { defaultCapabilities: DEFAULT_CAPABILITIES, layer, layerWithRouter, mount, fromCase, run, runStack } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHarness };
