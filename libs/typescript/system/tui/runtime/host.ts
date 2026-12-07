import { type OpenTui, OpenTuiCommand, OpenTuiHost } from '@effect/ui-opentui';
import type { ColorScheme } from '@rasm/color/scheme';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, Context, Effect, Layer, Match, Option, Predicate, Result, Schema } from 'effect';
import { Socket } from 'effect/socket';
import { type Component, type Router, RouterStack, type View } from 'effect/ui';
import { TuiError } from '#/errors';
import { TerminalCapabilities } from '#/runtime/capabilities';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

interface RunOptions<V extends View.Elements, RF = never, Events = unknown> extends OpenTuiHost.MountOptions<V, RF, Events> {
    readonly io?: Parameters<typeof TerminalCapabilities.detect>[0] | undefined;
    readonly allowNonTty?: boolean | undefined;
    readonly appearance?: TuiTokens['appearance'] | undefined;
    readonly scheme?: ColorScheme | undefined;
    readonly devTools?: Parameters<typeof TuiHost.devToolsLayer>[0] | undefined;
    readonly telemetry?: (Omit<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target'> & Partial<Pick<Parameters<typeof NodeTelemetry.layerFromConfig>[0], 'target'>>) | undefined;
}

// --- [SERVICES] ------------------------------------------------------------------------

class TuiHost extends Context.Service<TuiHost, { readonly capabilities: TerminalCapabilities; readonly tokens: TuiTokens }>()('@rasm/tui/runtime/host/TuiHost') {
    static readonly fromCapabilities = (capabilities: TerminalCapabilities, { appearance = capabilities.appearance, scheme }: { readonly appearance?: TuiTokens['appearance'] | undefined; readonly scheme?: ColorScheme | undefined } = {}): TuiHost['Service'] => ({
        capabilities,
        tokens: appearance === 'monochrome' || capabilities.colorDepth === 1 ? TuiTokens.monochrome : TuiTokens.of({ scheme, appearance, colorDepth: capabilities.colorDepth }),
    });

    static readonly devToolsLayer = ({
        enabled,
        server,
        size,
        maxEntryBytes,
        webSocket = Socket.layerWebSocketConstructorGlobal,
    }: { readonly enabled?: boolean | undefined; readonly server?: string | undefined; readonly size?: number | undefined; readonly maxEntryBytes?: number | undefined; readonly webSocket?: Layer.Layer<Socket.WebSocketConstructor> | undefined } = {}) =>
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
        }).pipe(Layer.unwrap);

    static readonly clipboard = {
        write: <Msg>(text: string, onResult: (result: Result.Result<'written' | 'sent', TuiError>) => Msg, options?: OpenTui.ClipboardOptions) => OpenTuiCommand.writeClipboardText(text, ({ status }) => onResult(decodeStatus('write', status)), options),
        read: <Msg>(onResult: (result: Result.Result<Option.Option<string>, TuiError>) => Msg, options?: OpenTui.ClipboardOptions) =>
            OpenTuiCommand.readClipboardText(
                (result) =>
                    onResult(
                        Match.value(result).pipe(
                            Match.when({ status: 'read' }, ({ text }) => Result.succeed(Option.some(text))),
                            Match.when({ status: 'empty' }, () => Result.succeedNone),
                            Match.when({ status: Match.is('unsupported', 'failed') }, ({ status }) => Result.fail(TuiError.of({ _tag: 'Clipboard', operation: 'read', status }, 'clipboard')())),
                            Match.exhaustive,
                        ),
                    ),
                options,
            ),
        clear: <Msg>(onResult: (result: Result.Result<'cleared' | 'sent', TuiError>) => Msg, options?: OpenTui.ClipboardOptions) => OpenTuiCommand.clearClipboard(({ status }) => onResult(decodeStatus('clear', status)), options),
    };

    static readonly run = Effect.fnUntraced(function* <Name extends string, Props, Model, Msg, Events, R, V extends View.Elements, L, RF = never, RP = never>(
        component: Component.Members<Name, Props, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        props: Component.PropsInput<Props, never, RP>,
        { io, allowNonTty = false, appearance, scheme, devTools, telemetry, renderer, ...mount }: RunOptions<V, RF, Events> = {},
    ) {
        const detected = yield* TerminalCapabilities.detect(io);
        const host = TuiHost.fromCapabilities(allowNonTty ? detected : yield* TerminalCapabilities.requireInteractive(detected), { appearance, scheme });
        yield* OpenTuiHost.run(component, props, {
            ...mount,
            renderer: { exitOnCtrlC: true, exitSignals: ['SIGINT', 'SIGTERM', 'SIGHUP'], clearOnShutdown: true, ...(host.tokens.colors.canvas === undefined ? undefined : { backgroundColor: host.tokens.colors.canvas }), ...renderer },
        }).pipe(
            Effect.provideService(TuiHost, host),
            Effect.provide([telemetry === undefined ? Layer.empty : NodeTelemetry.layerFromConfig({ target: 'file', ...telemetry }), TuiHost.devToolsLayer(devTools)]),
            Effect.withSpan('tui.run', { attributes: { 'tui.component': component.definition.name, 'tui.term': host.capabilities.term, 'tui.color_depth': host.capabilities.colorDepth, 'tui.appearance': host.tokens.appearance } }),
        );
    });

    static readonly runStack = <Name extends string, U extends Router.Routes, Model, Msg, Events, R, V extends View.Elements, L, RF = never>(
        component: Component.Members<Name, { readonly stack: RouterStack.Stack<U['Type']> }, Model, Msg, Events, R, V, L> & OpenTuiHost.OpenTuiRoot<V>,
        routes: U,
        { url, load, exit, ...options }: RunOptions<V, RF, Events> & Omit<RouterStack.Options, 'routes'> = {},
    ) => TuiHost.run(component, RouterStack.props(routes), options).pipe(Effect.provide(RouterStack.layer({ routes, url, load, exit })));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStatus = <S extends string>(operation: 'write' | 'clear', status: S | 'unsupported' | 'failed'): Result.Result<S, TuiError> =>
    Schema.is(TuiError.fields.reason.cases.Clipboard.fields.status)(status) ? Result.fail(TuiError.of({ _tag: 'Clipboard', operation, status }, 'clipboard')()) : Result.succeed(status);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiHost };
