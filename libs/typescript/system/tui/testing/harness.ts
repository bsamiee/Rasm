import type { OpenTui, OpenTuiHost } from '@effect/ui-opentui';
import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { Effect, Layer, type Scope } from 'effect';
import { type Component, type Router, RouterStack, type View } from 'effect/ui';
import { type Case, type Play, TestHost } from 'effect/ui/testing';
import { TerminalCapabilities, type TuiCapabilities, TuiHost, type TuiTheme } from '#/runtime/host';
import type { ThemeAppearance } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyStroke = string | { readonly key: string; readonly details?: OpenTuiPlay.KeyDetails | undefined };

interface HarnessLayerOptions {
    readonly budget?: number | undefined;
    readonly logSize?: number | undefined;
    readonly flush?: TestHost.Flush | undefined;
    readonly capabilities?: TerminalCapabilities | undefined;
    readonly appearance?: ThemeAppearance | undefined;
}

interface HarnessRouterOptions extends HarnessLayerOptions {
    readonly router: RouterStack.Options;
}

interface TuiSession<Model, Msg, Events, Props = never> {
    readonly play: OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>;
    readonly root: TestHost.TestRoot<Model, Msg, Events, Props>;
    readonly events: TestOpenTuiEvents.TestOpenTuiEvents;
    readonly host: TestOpenTuiEvents.TestOpenTuiHost;
    readonly pressKeys: (strokes: readonly KeyStroke[]) => Effect.Effect<void, Play.StepError>;
    readonly timeline: () => string;
    readonly hasQuit: () => boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TEST_CAPABILITIES = TerminalCapabilities.make({
    isTty: true,
    noColor: false,
    colorDepth: 'truecolor',
    term: 'xterm-256color',
    appearance: 'dark',
    columns: 120,
    rows: 40,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildSession = <Model, Msg, Events, Props>(play: OpenTuiPlay.OpenTuiPlay<Model, Msg, Events, Props>, events: TestOpenTuiEvents.TestOpenTuiEvents, host: TestOpenTuiEvents.TestOpenTuiHost): TuiSession<Model, Msg, Events, Props> => ({
    play,
    root: play.root,
    events,
    host,
    pressKeys: (strokes) => Effect.forEach(strokes, (stroke) => (typeof stroke === 'string' ? play.pressKey(stroke) : play.pressKey(stroke.key, stroke.details)), { discard: true }),
    timeline: () => TestHost.formatTimeline(play.root.log()),
    hasQuit: () => host.actions.some((action) => action._tag === 'Quit'),
});

const mount = <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
): Effect.Effect<TuiSession<Model, Msg, Events, Props>, Play.StepError, Exclude<R | RP, OpenTui.Host> | TestHost.TestHost | TestOpenTuiEvents.TestOpenTuiEvents | TestOpenTuiEvents.TestOpenTuiHost | Scope.Scope> =>
    Effect.gen(function* () {
        const play = yield* OpenTuiPlay.make(component, props);
        const events = yield* TestOpenTuiEvents.TestOpenTuiEvents;
        const host = yield* TestOpenTuiEvents.TestOpenTuiHost;
        return buildSession(play, events, host);
    });

const fromCase = <C extends Case.AnyComponent, R>(testCase: Case.Case<C, R>): Effect.Effect<TuiSession<Component.Model<C>, Component.Message<C>, Component.Events<C>>, Play.StepError, Exclude<R, OpenTui.Host> | TestHost.TestHost | TestOpenTuiEvents.TestOpenTuiEvents | TestOpenTuiEvents.TestOpenTuiHost | Scope.Scope> =>
    Effect.gen(function* () {
        const play = yield* OpenTuiPlay.fromCase(testCase);
        const events = yield* TestOpenTuiEvents.TestOpenTuiEvents;
        const host = yield* TestOpenTuiEvents.TestOpenTuiHost;
        return buildSession(play, events, host);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = (options: HarnessLayerOptions = {}) => {
    const capabilities = options.capabilities ?? DEFAULT_TEST_CAPABILITIES;
    return Layer.mergeAll(TestOpenTuiEvents.layer, TuiHost.layerCapabilities(capabilities, options.appearance)).pipe(
        Layer.provideMerge(
            TestHost.layer({
                ...(options.budget === undefined ? undefined : { budget: options.budget }),
                ...(options.logSize === undefined ? undefined : { logSize: options.logSize }),
                ...(options.flush === undefined ? undefined : { flush: options.flush }),
            }),
        ),
    );
};

const layerWithRouter = (options: HarnessRouterOptions): Layer.Layer<TestHost.TestHost | TestOpenTuiEvents.TestOpenTuiEvents | TestOpenTuiEvents.TestOpenTuiHost | OpenTui.Host | TuiCapabilities | TuiTheme | Router.Services> => RouterStack.layer(options.router).pipe(Layer.provideMerge(layer(options)));

const run = <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, A, E, RProg = never, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
    program: (session: TuiSession<Model, Msg, Events, Props>) => Effect.Effect<A, E, RProg>,
    options: HarnessLayerOptions = {},
) => mount(component, props).pipe(Effect.flatMap(program), Effect.scoped, Effect.provide(layer(options)));

const TuiHarness = {
    defaultCapabilities: DEFAULT_TEST_CAPABILITIES,
    layer,
    layerWithRouter,
    mount,
    fromCase,
    run,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHarness, type HarnessLayerOptions, type HarnessRouterOptions, type KeyStroke, type TuiSession };
