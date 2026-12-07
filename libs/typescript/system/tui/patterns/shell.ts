import type { OpenTui } from '@effect/ui-opentui';
import { Schema } from 'effect';
import { RouterStack, type View } from 'effect/ui';
import { type ShortcutHint, StatusBar, type StatusBarOptions } from '#/patterns/status-bar';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type ShellPane = typeof ShellPane.Type;
type FocusDirection = 'next' | 'previous';

interface SidePanelOptions<Msg, R = never> {
    readonly title?: string | undefined;
    readonly width?: number | `${number}%` | undefined;
    readonly visible?: boolean | undefined;
    readonly content: OpenTui.NoTextInput<Msg, R>;
}

interface MainStackViewport<Route, N extends View.Content<never, unknown>> {
    readonly _tag: 'Stack';
    readonly title?: string | undefined;
    readonly entries: RouterStack.Stack<Route>;
    readonly screen: RouterStack.ScreensOptions<Route, N>['screen'];
}

interface MainContentViewport<Msg, R = never> {
    readonly _tag: 'Content';
    readonly title?: string | undefined;
    readonly content: OpenTui.NoTextInput<Msg, R>;
}

interface ShellShortcutHandlers<Msg> {
    readonly nextPane: Msg;
    readonly previousPane: Msg;
    readonly toggleSidebar?: Msg | undefined;
    readonly toggleInspector?: Msg | undefined;
}

interface AppShellOptions<Msg, Route, N extends View.Content<never, unknown>, RS = never, RM = never, RI = never, RO = never> {
    readonly title: string;
    readonly subtitle?: string | undefined;
    readonly headerRight?: string | undefined;
    readonly activePane: ShellPane;
    readonly tokens?: TuiTokens | undefined;
    readonly sidebar?: SidePanelOptions<Msg, RS> | undefined;
    readonly main: MainStackViewport<Route, N> | MainContentViewport<Msg, RM>;
    readonly inspector?: SidePanelOptions<Msg, RI> | undefined;
    readonly statusBar: StatusBarOptions<Msg>;
    readonly overlay?: OpenTui.NoTextInput<Msg, RO> | undefined;
    readonly onFocusPane?: ((pane: ShellPane) => Msg) | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const ShellPane = Schema.Literals(['sidebar', 'main', 'inspector']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const visiblePanes = (options: { readonly hasSidebar: boolean; readonly hasInspector: boolean }): readonly ShellPane[] => [...(options.hasSidebar ? (['sidebar'] as const) : []), 'main', ...(options.hasInspector ? (['inspector'] as const) : [])];

const cycleFocus = (current: ShellPane, panes: readonly ShellPane[], direction: FocusDirection = 'next'): ShellPane => {
    if (panes.length === 0) {
        return 'main';
    }
    const index = panes.indexOf(current);
    if (index === -1) {
        return panes[0] ?? 'main';
    }
    const delta = direction === 'next' ? 1 : -1;
    return panes[(index + delta + panes.length) % panes.length] ?? 'main';
};

const shortcuts = <Msg>(handlers: ShellShortcutHandlers<Msg>): readonly ShortcutHint<Msg>[] => [
    { key: 'tab', shift: true, message: handlers.previousPane, label: 'prev pane', whileTyping: false },
    { key: 'tab', shift: false, message: handlers.nextPane, label: 'next pane', whileTyping: false },
    ...(handlers.toggleSidebar === undefined ? [] : [{ key: 'b', mod: true, message: handlers.toggleSidebar, label: 'sidebar', whileTyping: true }]),
    ...(handlers.toggleInspector === undefined ? [] : [{ key: 'i', mod: true, message: handlers.toggleInspector, label: 'inspector', whileTyping: true }]),
];

const renderPaneBox = <Msg, R>(h: OpenTui.H<Msg>, pane: ShellPane, activePane: ShellPane, tokens: TuiTokens, style: OpenTui.TagStyleMap['box'], title: string | undefined, onFocusPane: ((pane: ShellPane) => Msg) | undefined, content: OpenTui.NoTextInput<Msg, R>) => {
    const focused = pane === activePane;
    const decoratedTitle = title !== undefined && focused ? `${tokens.chrome.focusIndicator} ${title}` : title;
    const box = h.box
        .style({
            ...tokens.panelStyle({ focused }),
            flexDirection: 'column',
            focusable: true,
            ...style,
        })
        .title(decoratedTitle)
        .children(content);
    return onFocusPane === undefined ? box : box.on('mousedown', onFocusPane(pane));
};

const view = <Msg, Route = never, N extends View.Content<never, unknown> = never, RS = never, RM = never, RI = never, RO = never>(h: OpenTui.H<Msg>, options: AppShellOptions<Msg, Route, N, RS, RM, RI, RO>) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const showSidebar = options.sidebar !== undefined && options.sidebar.visible !== false;
    const showInspector = options.inspector !== undefined && options.inspector.visible !== false;
    const mainChildren: OpenTui.NoTextInput<Msg, RM | View.Requirements<N>> = options.main._tag === 'Stack' ? RouterStack.Screens(h, { entries: options.main.entries, screen: options.main.screen }) : options.main.content;
    return h.box
        .style({
            width: '100%',
            height: '100%',
            flexDirection: 'column',
            ...(tokens.surface.canvas === undefined ? undefined : { backgroundColor: tokens.surface.canvas }),
        })
        .children(
            h.box
                .style({
                    width: '100%',
                    height: 1,
                    flexDirection: 'row',
                    justifyContent: 'space-between',
                    alignItems: 'center',
                    paddingX: 1,
                    ...(tokens.surface.elevated === undefined ? undefined : { backgroundColor: tokens.surface.elevated }),
                })
                .children(
                    h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(tokens.textStyle('primary', { bold: true })).children(options.title), options.subtitle !== undefined && h.text.style(tokens.textStyle('muted')).children(options.subtitle)),
                    options.headerRight !== undefined && h.text.style(tokens.textStyle('accent')).children(options.headerRight),
                ),
            h.box
                .style({ flexGrow: 1, width: '100%', flexDirection: 'row' })
                .children(
                    showSidebar && renderPaneBox(h, 'sidebar', options.activePane, tokens, { width: options.sidebar.width ?? 28 }, options.sidebar.title, options.onFocusPane, options.sidebar.content),
                    renderPaneBox(h, 'main', options.activePane, tokens, { flexGrow: 1 }, options.main.title, options.onFocusPane, mainChildren),
                    showInspector && renderPaneBox(h, 'inspector', options.activePane, tokens, { width: options.inspector.width ?? 32 }, options.inspector.title, options.onFocusPane, options.inspector.content),
                ),
            StatusBar.view(h, { ...options.statusBar, tokens: options.statusBar.tokens ?? tokens }),
            options.overlay ?? false,
        );
};

const AppShell = {
    Pane: ShellPane,
    visiblePanes,
    cycleFocus,
    shortcuts,
    view,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell, ShellPane, type AppShellOptions, type FocusDirection, type MainContentViewport, type MainStackViewport, type ShellShortcutHandlers, type SidePanelOptions };
