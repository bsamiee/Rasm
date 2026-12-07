import process from 'node:process';
import { type OpenTui, OpenTuiHost } from '@effect/ui-opentui';
import type { ThemeMode } from '@opentui/core';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, Context, Effect, Layer, Match, Option, Predicate, type Record, Result, Schema, String } from 'effect';
import { Socket } from 'effect/socket';
import { type Component, type Router, RouterStack, type View } from 'effect/ui';
import { TuiError } from '#/error';
import { ColorDepth, type ThemeAppearance, TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

interface TerminalStream {
    readonly isTTY?: boolean | undefined;
    readonly columns?: number | undefined;
    readonly rows?: number | undefined;
    readonly getColorDepth?: (() => number) | undefined;
}

interface TerminalIo {
    readonly stdin?: Pick<TerminalStream, 'isTTY'> | undefined;
    readonly stdout?: TerminalStream | undefined;
    readonly env?: Record.ReadonlyRecord<string, string | undefined> | undefined;
}

interface DevToolsOptions {
    readonly enabled?: boolean | undefined;
    readonly server?: string | undefined;
    readonly size?: number | undefined;
    readonly maxEntryBytes?: number | undefined;
    readonly webSocket?: Layer.Layer<Socket.WebSocketConstructor> | undefined;
}

type TelemetryOptions = Omit<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target'> & {
    readonly target?: 'file' | 'stderr' | undefined;
};

interface RunOptions<V extends View.Elements, RF = never, Events = unknown> extends OpenTuiHost.MountOptions<V, RF, Events> {
    readonly io?: TerminalIo | undefined;
    readonly allowNonTty?: boolean | undefined;
    readonly appearance?: ThemeAppearance | undefined;
    readonly devTools?: DevToolsOptions | false | undefined;
    readonly telemetry?: TelemetryOptions | false | undefined;
}

interface RunStackOptions<V extends View.Elements, RF = never, Events = unknown> extends RunOptions<V, RF, Events> {
    readonly url?: string | undefined;
    readonly load?: ((href: string) => void) | undefined;
    readonly exit?: (() => void) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXIT_SIGNALS: readonly NodeJS.Signals[] = ['SIGINT', 'SIGTERM', 'SIGHUP'];
const DISABLED_VALUES = new Set(['0', 'false', 'off', 'no']);
const ENABLED_VALUES = new Set(['1', 'true', 'on', 'yes']);

// --- [MODELS] --------------------------------------------------------------------------

const AppearanceMode = Schema.Literals(['dark', 'light'] satisfies readonly ThemeMode[]);

class TerminalCapabilities extends Schema.Class<TerminalCapabilities, { readonly brand: unique symbol }>('TerminalCapabilities')({
    isTty: Schema.Boolean,
    noColor: Schema.Boolean,
    colorDepth: ColorDepth,
    term: Schema.String,
    appearance: AppearanceMode,
    columns: Schema.Int,
    rows: Schema.Int,
}) {
    static readonly detect = (io: TerminalIo = {}): Effect.Effect<TerminalCapabilities> =>
        Effect.sync(() => {
            const env = io.env ?? process.env;
            const stdin = io.stdin ?? process.stdin;
            const stdout = io.stdout ?? process.stdout;
            const term = Option.fromNullishOr(env['TERM']?.trim()).pipe(
                Option.filter(String.isNonEmpty),
                Option.getOrElse(() => 'unknown'),
            );
            const isTty = stdin.isTTY === true && stdout.isTTY === true;
            const noColor = (env['NO_COLOR'] !== undefined && env['NO_COLOR'] !== '') || term === 'dumb';
            const colorDepth = detectColorDepth(env, stdout, term, noColor);
            return TerminalCapabilities.make({
                isTty,
                noColor,
                colorDepth,
                term,
                appearance: detectAppearance(env['COLORFGBG']),
                columns: stdout.columns ?? 80,
                rows: stdout.rows ?? 24,
            });
        });

    static readonly requireInteractive = (capabilities: TerminalCapabilities): Effect.Effect<TerminalCapabilities, TuiError> =>
        Match.value(capabilities).pipe(
            Match.when({ isTty: false }, () => TuiError.capability('tty', 'terminal host requires an interactive TTY')()),
            Match.when({ term: 'dumb' }, () => TuiError.capability('interactive', 'terminal host requires a capable TERM')()),
            Match.orElse(() => Effect.succeed(capabilities)),
        );

    tokens(preferred?: ThemeAppearance): TuiTokens {
        return TuiTokens.resolve(this, preferred);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class TuiCapabilities extends Context.Service<TuiCapabilities, TerminalCapabilities>()('@rasm/tui/runtime/host/TuiCapabilities') {}

class TuiTheme extends Context.Service<TuiTheme, TuiTokens>()('@rasm/tui/runtime/host/TuiTheme') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const detectColorDepth = (env: Record.ReadonlyRecord<string, string | undefined>, stdout: TerminalStream, term: string, noColor: boolean): ColorDepth => {
    if (noColor) {
        return 'none';
    }
    const colorTerm = String.toLowerCase(env['COLORTERM'] ?? '');
    if (colorTerm.includes('truecolor') || colorTerm.includes('24bit')) {
        return 'truecolor';
    }
    const forceColor = env['FORCE_COLOR']?.trim();
    if (forceColor === '0') {
        return 'none';
    }
    if (forceColor === '3') {
        return 'truecolor';
    }
    if (forceColor === '2') {
        return 'ansi256';
    }
    if (forceColor === '1') {
        return 'ansi16';
    }
    if (stdout.isTTY === true && Predicate.isFunction(stdout.getColorDepth)) {
        const bits = stdout.getColorDepth();
        if (bits >= 24) {
            return 'truecolor';
        }
        if (bits >= 8) {
            return 'ansi256';
        }
        return bits >= 4 ? 'ansi16' : 'none';
    }
    if (String.toLowerCase(term).includes('256color')) {
        return 'ansi256';
    }
    return stdout.isTTY === true ? 'ansi16' : 'none';
};

const detectAppearance = (colorFgBg: string | undefined): ThemeMode => {
    const background = colorFgBg?.split(';').at(-1);
    const parsed = background === undefined ? Option.none() : Schema.decodeOption(Schema.FiniteFromString)(background);
    return Option.isSome(parsed) && parsed.value >= 7 && parsed.value !== 8 ? 'light' : 'dark';
};

const parseDevToolsConfig = (raw: Option.Option<string>, options: DevToolsOptions | undefined): Option.Option<string | undefined> => {
    if (options?.enabled === false) {
        return Option.none();
    }
    if (options?.enabled === true) {
        return Option.some(options.server);
    }
    return Option.flatMap(raw, (value) => {
        const trimmed = value.trim();
        const lower = String.toLowerCase(trimmed);
        if (trimmed === '' || DISABLED_VALUES.has(lower)) {
            return Option.none();
        }
        return Option.some(ENABLED_VALUES.has(lower) ? options?.server : trimmed);
    });
};

const devToolsLayer = (options?: DevToolsOptions | false): Layer.Layer<never, TuiError> => {
    if (options === false) {
        return Layer.empty;
    }
    return Effect.gen(function* () {
        const raw = yield* Config.String('EFFECT_UI_DEVTOOLS').pipe(Config.option, Effect.orElseSucceed(Option.none<string>));
        const target = parseDevToolsConfig(raw, options);
        if (Option.isNone(target)) {
            return Layer.empty;
        }
        const server = target.value;
        const headless = yield* Effect.tryPromise({
            try: () => import('@effect/ui-devtools/DevToolsHeadless'),
            catch: TuiError.devtools('@effect/ui-devtools/DevToolsHeadless', server),
        });
        const wsLayer = options?.webSocket ?? Socket.layerWebSocketConstructorGlobal;
        return headless
            .layerWebSocket({
                host: 'terminal',
                ...(server === undefined ? undefined : { server }),
                ...(options?.size === undefined ? undefined : { size: options.size }),
                ...(options?.maxEntryBytes === undefined ? undefined : { maxEntryBytes: options.maxEntryBytes }),
            })
            .pipe(Layer.provide(wsLayer));
    }).pipe(Layer.unwrap);
};

const decodeClipboardWrite = (result: OpenTui.ClipboardWrite, subject = 'clipboard'): Result.Result<'written' | 'sent', TuiError> =>
    Match.value(result.status).pipe(
        Match.whenOr('written', 'sent', (status) => Result.succeed(status)),
        Match.whenOr('unsupported', 'failed', (status) => Result.fail(TuiError.clipboard('write', status, subject)())),
        Match.exhaustive,
    );

const decodeClipboardRead = (result: OpenTui.ClipboardRead, subject = 'clipboard'): Result.Result<Option.Option<string>, TuiError> =>
    Match.value(result).pipe(
        Match.when({ status: 'read' }, ({ text }) => Result.succeed(Option.some(text))),
        Match.when({ status: 'empty' }, () => Result.succeed(Option.none<string>())),
        Match.when({ status: 'unsupported' }, () => Result.fail(TuiError.clipboard('read', 'unsupported', subject)())),
        Match.when({ status: 'failed' }, () => Result.fail(TuiError.clipboard('read', 'failed', subject)())),
        Match.exhaustive,
    );

const decodeClipboardClear = (result: OpenTui.ClipboardClear, subject = 'clipboard'): Result.Result<'cleared' | 'sent', TuiError> =>
    Match.value(result.status).pipe(
        Match.whenOr('cleared', 'sent', (status) => Result.succeed(status)),
        Match.whenOr('unsupported', 'failed', (status) => Result.fail(TuiError.clipboard('clear', status, subject)())),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const telemetryLayer = (telemetry: TelemetryOptions | false | undefined): Layer.Layer<never> => (telemetry === undefined || telemetry === false ? Layer.empty : NodeTelemetry.layerFromConfig({ ...telemetry, target: telemetry.target ?? 'file' }));

const run = Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
    options: RunOptions<V, RF, Events> = {},
) {
    const { io, allowNonTty = false, appearance, devTools, telemetry, renderer, ...mountOptions } = options;
    const detected = yield* TerminalCapabilities.detect(io);
    const capabilities = allowNonTty ? detected : yield* TerminalCapabilities.requireInteractive(detected);
    const tokens = capabilities.tokens(appearance);
    const contextLayer = Layer.mergeAll(Layer.succeed(TuiCapabilities, capabilities), Layer.succeed(TuiTheme, tokens), telemetryLayer(telemetry), devToolsLayer(devTools));
    const rendererConfig: OpenTuiHost.LayerConfig = {
        exitOnCtrlC: true,
        exitSignals: [...DEFAULT_EXIT_SIGNALS],
        clearOnShutdown: true,
        ...renderer,
    };
    yield* OpenTuiHost.run(component, props, { ...mountOptions, renderer: rendererConfig }).pipe(
        Effect.provide(contextLayer),
        Effect.withSpan('tui.run', {
            attributes: {
                'tui.component': component.definition.name,
                'tui.term': capabilities.term,
                'tui.color_depth': capabilities.colorDepth,
                'tui.appearance': tokens.appearance,
            },
        }),
    );
});

const runStack = <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, RF = never>(
    component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    routes: U,
    options: RunStackOptions<V, RF, Events> = {},
) => {
    const { url, load, exit, ...runOptions } = options;
    const routerLayer = RouterStack.layer({
        routes,
        ...(url === undefined ? undefined : { url }),
        ...(load === undefined ? undefined : { load }),
        ...(exit === undefined ? undefined : { exit }),
    });
    return run(component, RouterStack.props(routes), runOptions).pipe(Effect.provide(routerLayer));
};

const TuiHost = {
    detect: TerminalCapabilities.detect,
    requireInteractive: TerminalCapabilities.requireInteractive,
    devToolsLayer,
    decodeClipboardWrite,
    decodeClipboardRead,
    decodeClipboardClear,
    run,
    runStack,
    teardown: NodeTelemetry.teardown,
    layerCapabilities: (capabilities: TerminalCapabilities, appearance?: ThemeAppearance) => Layer.merge(Layer.succeed(TuiCapabilities, capabilities), Layer.succeed(TuiTheme, capabilities.tokens(appearance))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TerminalCapabilities, TuiCapabilities, TuiHost, TuiTheme, type DevToolsOptions, type RunOptions, type RunStackOptions, type TelemetryOptions, type TerminalIo, type TerminalStream };
