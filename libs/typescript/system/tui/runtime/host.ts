import process from 'node:process';
import { type OpenTui, OpenTuiCommand, OpenTuiHost } from '@effect/ui-opentui';
import type { ThemeMode } from '@opentui/core';
import type { ColorScheme } from '@rasm/color/scheme';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, Context, Effect, Layer, Match, Option, Predicate, Record, Result, Schema, String } from 'effect';
import type { Socket } from 'effect/socket';
import { type Component, type Router, RouterStack, type View } from 'effect/ui';
import { TuiError } from '#/error';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

interface TerminalIo {
    readonly stdin?: { readonly isTTY?: boolean | undefined } | undefined;
    readonly stdout?: { readonly isTTY?: boolean | undefined; readonly columns?: number | undefined; readonly rows?: number | undefined; readonly getColorDepth?: (() => number) | undefined } | undefined;
    readonly env?: Record.ReadonlyRecord<string, string | undefined> | undefined;
}

interface DevToolsConfig {
    readonly enabled?: boolean | undefined;
    readonly server?: string | undefined;
    readonly size?: number | undefined;
    readonly maxEntryBytes?: number | undefined;
    readonly webSocket?: Layer.Layer<Socket.WebSocketConstructor> | undefined;
}

interface RunOptions<V extends View.Elements, RF = never, Events = unknown> extends OpenTuiHost.MountOptions<V, RF, Events> {
    readonly io?: TerminalIo | undefined;
    readonly allowNonTty?: boolean | undefined;
    readonly appearance?: (typeof TuiTokens.Appearance)['Type'] | undefined;
    readonly scheme?: ColorScheme | undefined;
    readonly devTools?: DevToolsConfig | false | undefined;
    readonly telemetry?: (Omit<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target'> & { readonly target?: 'file' | 'stderr' | undefined }) | false | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FORCE_COLOR_DEPTH: Record.ReadonlyRecord<string, (typeof TuiTokens.ColorDepth)['Type']> = { '0': 'none', '1': 'ansi16', '2': 'ansi256', '3': 'truecolor' };
const DISABLED_VALUES = new Set(['0', 'false', 'off', 'no']);
const ENABLED_VALUES = new Set(['1', 'true', 'on', 'yes']);

// --- [MODELS] --------------------------------------------------------------------------

class TerminalCapabilities extends Schema.Opaque<TerminalCapabilities>()(
    Schema.Struct({
        isTty: Schema.Boolean,
        noColor: Schema.Boolean,
        colorDepth: TuiTokens.ColorDepth,
        term: Schema.String,
        appearance: Schema.Literals(['dark', 'light'] satisfies readonly ThemeMode[]),
        columns: Schema.Int,
        rows: Schema.Int,
    }),
) {
    static readonly detect = (io: TerminalIo = {}): Effect.Effect<TerminalCapabilities> =>
        Effect.sync(() => {
            const env = io.env ?? process.env;
            const stdin = io.stdin ?? process.stdin;
            const stdout = io.stdout ?? process.stdout;
            const term = Option.fromNullishOr(env['TERM']?.trim()).pipe(
                Option.filter(String.isNonEmpty),
                Option.getOrElse(() => 'unknown'),
            );
            const noColor = (env['NO_COLOR'] !== undefined && env['NO_COLOR'] !== '') || term === 'dumb';
            return TerminalCapabilities.make({
                isTty: stdin.isTTY === true && stdout.isTTY === true,
                noColor,
                colorDepth: detectColorDepth(env, stdout, term, noColor),
                term,
                appearance: detectAppearance(env['COLORFGBG']),
                columns: stdout.columns ?? 80,
                rows: stdout.rows ?? 24,
            });
        });

    static readonly requireInteractive = (capabilities: TerminalCapabilities): Effect.Effect<TerminalCapabilities, TuiError> =>
        Match.value(capabilities).pipe(
            Match.when({ isTty: false }, () => TuiError.of({ _tag: 'Capability', capability: 'tty' }, 'terminal host requires an interactive TTY')()),
            Match.when({ term: 'dumb' }, () => TuiError.of({ _tag: 'Capability', capability: 'interactive' }, 'terminal host requires a capable TERM')()),
            Match.orElse(() => Effect.succeed(capabilities)),
        );

    static readonly tokens = (capabilities: TerminalCapabilities, preferred?: (typeof TuiTokens.Appearance)['Type'], scheme?: ColorScheme): TuiTokens => (scheme === undefined ? TuiTokens.resolve(capabilities, preferred) : TuiTokens.fromScheme(scheme, capabilities, preferred));
}

// --- [SERVICES] ------------------------------------------------------------------------

class CapabilitiesService extends Context.Service<CapabilitiesService, TerminalCapabilities>()('@rasm/tui/runtime/host/CapabilitiesService') {}
class ThemeService extends Context.Service<ThemeService, TuiTokens>()('@rasm/tui/runtime/host/ThemeService') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const detectColorDepth = (env: Record.ReadonlyRecord<string, string | undefined>, stdout: NonNullable<TerminalIo['stdout']>, term: string, noColor: boolean): (typeof TuiTokens.ColorDepth)['Type'] => {
    if (noColor) {
        return 'none';
    }
    const colorTerm = String.toLowerCase(env['COLORTERM'] ?? '');
    if (colorTerm.includes('truecolor') || colorTerm.includes('24bit')) {
        return 'truecolor';
    }
    const forced = Option.flatMap(Option.fromNullishOr(env['FORCE_COLOR']?.trim()), (value) => Record.get(FORCE_COLOR_DEPTH, value));
    if (Option.isSome(forced)) {
        return forced.value;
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
    const parsed = Option.fromNullishOr(colorFgBg?.split(';').at(-1)).pipe(Option.flatMap(Schema.decodeOption(Schema.FiniteFromString)));
    return Option.isSome(parsed) && parsed.value >= 7 && parsed.value !== 8 ? 'light' : 'dark';
};

const resolveDevToolsServer = (raw: Option.Option<string>, options?: DevToolsConfig): Option.Option<string | undefined> => {
    if (options?.enabled === false) {
        return Option.none();
    }
    if (options?.enabled === true) {
        return Option.some(options.server);
    }
    return Option.flatMap(raw, (value) => {
        const trimmed = value.trim();
        const lower = String.toLowerCase(trimmed);
        return trimmed === '' || DISABLED_VALUES.has(lower) ? Option.none() : Option.some(ENABLED_VALUES.has(lower) ? options?.server : trimmed);
    });
};

const decodeClipboardStatus = <S extends 'written' | 'cleared' | 'sent'>(operation: 'write' | 'clear', status: S | 'unsupported' | 'failed', subject = 'clipboard'): Result.Result<S, TuiError> =>
    status === 'unsupported' || status === 'failed' ? Result.fail(TuiError.of({ _tag: 'Clipboard', operation, status }, subject)()) : Result.succeed(status);

const decodeClipboardRead = (result: OpenTui.ClipboardRead, subject = 'clipboard'): Result.Result<Option.Option<string>, TuiError> =>
    Match.value(result).pipe(
        Match.when({ status: 'read' }, ({ text }) => Result.succeed(Option.some(text))),
        Match.when({ status: 'empty' }, () => Result.succeed(Option.none<string>())),
        Match.when({ status: 'unsupported' }, () => Result.fail(TuiError.of({ _tag: 'Clipboard', operation: 'read', status: 'unsupported' }, subject)())),
        Match.when({ status: 'failed' }, () => Result.fail(TuiError.of({ _tag: 'Clipboard', operation: 'read', status: 'failed' }, subject)())),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const devToolsLayer = (options?: DevToolsConfig | false): Layer.Layer<never, TuiError> => {
    if (options === false) {
        return Layer.empty;
    }
    return Effect.gen(function* () {
        const raw = yield* Config.String('EFFECT_UI_DEVTOOLS').pipe(Config.option, Effect.orElseSucceed(Option.none<string>));
        const target = resolveDevToolsServer(raw, options);
        if (Option.isNone(target)) {
            return Layer.empty;
        }
        const server = target.value;
        const headless = yield* Effect.tryPromise({
            try: () => import('@effect/ui-devtools/DevToolsHeadless'),
            catch: TuiError.of({ _tag: 'DevTools', ...(server === undefined ? undefined : { server }) }, '@effect/ui-devtools/DevToolsHeadless'),
        });
        const config = { server, size: options?.size, maxEntryBytes: options?.maxEntryBytes };
        return options?.webSocket === undefined ? headless.layer(config) : headless.layerWebSocket(config).pipe(Layer.provide(options.webSocket));
    }).pipe(Layer.unwrap);
};

const layer = (capabilities: TerminalCapabilities, appearance?: (typeof TuiTokens.Appearance)['Type'], scheme?: ColorScheme) => Layer.merge(Layer.succeed(CapabilitiesService, capabilities), Layer.succeed(ThemeService, TerminalCapabilities.tokens(capabilities, appearance, scheme)));

const run = Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
    component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    props: Component.PropsInput<Props, never, RP>,
    options: RunOptions<V, RF, Events> = {},
) {
    const { io, allowNonTty = false, appearance, scheme, devTools, telemetry, renderer, ...mountOptions } = options;
    const detected = yield* TerminalCapabilities.detect(io);
    const capabilities = allowNonTty ? detected : yield* TerminalCapabilities.requireInteractive(detected);
    const tokens = TerminalCapabilities.tokens(capabilities, appearance, scheme);
    const telemetryLayer = telemetry === undefined || telemetry === false ? Layer.empty : NodeTelemetry.layerFromConfig({ ...telemetry, target: telemetry.target ?? 'file' });
    const rendererConfig: OpenTuiHost.LayerConfig = { exitOnCtrlC: true, exitSignals: ['SIGINT', 'SIGTERM', 'SIGHUP'], clearOnShutdown: true, ...(tokens.surface.canvas === undefined ? undefined : { backgroundColor: tokens.surface.canvas }), ...renderer };
    yield* OpenTuiHost.run(component, props, { ...mountOptions, renderer: rendererConfig }).pipe(
        Effect.provide([layer(capabilities, appearance, scheme), telemetryLayer, devToolsLayer(devTools)]),
        Effect.withSpan('tui.run', { attributes: { 'tui.component': component.definition.name, 'tui.term': capabilities.term, 'tui.color_depth': capabilities.colorDepth, 'tui.appearance': tokens.appearance } }),
    );
});

const runStack = <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, RF = never>(
    component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
    routes: U,
    options: RunOptions<V, RF, Events> & Omit<RouterStack.Options, 'routes'> = {},
) => {
    const { url, load, exit, ...runOptions } = options;
    return run(component, RouterStack.props(routes), runOptions).pipe(Effect.provide(RouterStack.layer({ routes, url, load, exit })));
};

const TuiHost = {
    Capabilities: TerminalCapabilities,
    CapabilitiesService,
    Theme: ThemeService,
    detect: TerminalCapabilities.detect,
    requireInteractive: TerminalCapabilities.requireInteractive,
    layer,
    devToolsLayer,
    clipboard: {
        decodeWrite: (result: OpenTui.ClipboardWrite, subject = 'clipboard') => decodeClipboardStatus('write', result.status, subject),
        decodeRead: decodeClipboardRead,
        decodeClear: (result: OpenTui.ClipboardClear, subject = 'clipboard') => decodeClipboardStatus('clear', result.status, subject),
        write: <Msg>(text: string, onResult: (result: Result.Result<'written' | 'sent', TuiError>) => Msg, options?: OpenTui.ClipboardOptions) => OpenTuiCommand.writeClipboardText(text, (result) => onResult(decodeClipboardStatus('write', result.status)), options),
        read: <Msg>(onResult: (result: Result.Result<Option.Option<string>, TuiError>) => Msg, options?: OpenTui.ClipboardOptions) => OpenTuiCommand.readClipboardText((result) => onResult(decodeClipboardRead(result)), options),
        clear: <Msg>(onResult: (result: Result.Result<'cleared' | 'sent', TuiError>) => Msg, options?: OpenTui.ClipboardOptions) => OpenTuiCommand.clearClipboard((result) => onResult(decodeClipboardStatus('clear', result.status)), options),
    },
    run,
    runStack,
    teardown: NodeTelemetry.teardown,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
