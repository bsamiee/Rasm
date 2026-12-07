import process from 'node:process';
import type { OpenTui, OpenTuiKeyboard } from '@effect/ui-opentui';
import { Array, Match, Option, Predicate, Record, Schema } from 'effect';
import { RouterStack, UiSchema, type View } from 'effect/ui';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type ShellPane = (typeof Pane)['Type'];
type KeyPlatform = 'darwin' | 'other';
type ShortcutHint<Msg> = OpenTuiKeyboard.Shortcut<Msg> & { readonly label: string; readonly hidden?: boolean | undefined };
type KeyHint = { readonly keys: string; readonly label: string };
type SidePanel<Msg, R = never> = { readonly title?: string | undefined; readonly width?: number | `${number}%` | undefined; readonly visible?: boolean | undefined; readonly content: OpenTui.NoTextInput<Msg, R> };

interface StatusBarProps<Msg> {
    readonly mode: string;
    readonly route?: string | undefined;
    readonly hints?: readonly KeyHint[] | undefined;
    readonly shortcuts?: readonly ShortcutHint<Msg>[] | undefined;
    readonly activity?: (typeof Activity)['Type'] | undefined;
    readonly detail?: string | undefined;
    readonly tokens?: TuiTokens | undefined;
    readonly platform?: KeyPlatform | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEY_LABELS: Record.ReadonlyRecord<string, string> = { return: '⏎', enter: '⏎', escape: 'Esc', tab: 'Tab', space: 'Space', backspace: '⌫', delete: 'Del', up: '↑', down: '↓', left: '←', right: '→', pageup: 'PgUp', pagedown: 'PgDn', home: 'Home', end: 'End' };
const MODIFIER_PREFIXES = { darwin: { mod: '⌘', meta: '⌘', option: '⌥' }, other: { mod: 'Ctrl+', meta: 'Meta+', option: 'Alt+' } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Pane = Schema.Literals(['sidebar', 'main', 'inspector']);
const Activity = UiSchema.TaggedEnum({ Idle: {}, Busy: { label: Schema.String, count: Schema.optionalKey(Schema.Int) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const currentPlatform = (): KeyPlatform => (process.platform === 'darwin' ? 'darwin' : 'other');

const formatShortcut = <Msg>(shortcut: OpenTuiKeyboard.Shortcut<Msg>, platform: KeyPlatform = currentPlatform()): string => {
    const prefixes = MODIFIER_PREFIXES[platform];
    const base = Option.getOrElse(Record.get(KEY_LABELS, shortcut.key.toLowerCase()), () => (shortcut.key.length === 1 ? shortcut.key : shortcut.key.toUpperCase()));
    const key = shortcut.mod === true || shortcut.ctrl === true || shortcut.meta === true ? base.toUpperCase() : base;
    return [shortcut.mod === true ? prefixes.mod : undefined, shortcut.mod !== true && shortcut.ctrl === true ? 'Ctrl+' : undefined, shortcut.mod !== true && shortcut.meta === true ? prefixes.meta : undefined, shortcut.option === true ? prefixes.option : undefined, shortcut.shift === true ? 'Shift+' : undefined, key]
        .filter(Predicate.isNotUndefined)
        .join('');
};

const hintsFrom = <Msg>(items: readonly ShortcutHint<Msg>[], platform: KeyPlatform = currentPlatform()): readonly KeyHint[] => {
    const grouped = new Map<string, string[]>();
    for (const shortcut of items.filter((item) => item.hidden !== true)) {
        const formatted = formatShortcut(shortcut, platform);
        const existing = grouped.getOrInsertComputed(shortcut.label, () => []);
        if (!existing.includes(formatted)) {
            existing.push(formatted);
        }
    }
    return Iterator.from(grouped.entries())
        .map(([label, keys]) => ({ keys: keys.join('/'), label }))
        .toArray();
};

const visiblePanes = (options: { readonly hasSidebar: boolean; readonly hasInspector: boolean }): readonly ShellPane[] => [...(options.hasSidebar ? (['sidebar'] as const) : []), 'main', ...(options.hasInspector ? (['inspector'] as const) : [])];

const cycleFocus = (current: ShellPane, panes: readonly ShellPane[], direction: 'next' | 'previous' = 'next'): ShellPane => {
    const index = panes.indexOf(current);
    return index === -1 ? (panes[0] ?? 'main') : (panes[(index + (direction === 'next' ? 1 : -1) + panes.length) % panes.length] ?? 'main');
};

const shortcuts = <Msg>(handlers: { readonly nextPane: Msg; readonly previousPane: Msg; readonly toggleSidebar?: Msg | undefined; readonly toggleInspector?: Msg | undefined }): readonly ShortcutHint<Msg>[] => [
    { key: 'tab', shift: true, message: handlers.previousPane, label: 'prev pane', whileTyping: false },
    { key: 'tab', shift: false, message: handlers.nextPane, label: 'next pane', whileTyping: false },
    ...(handlers.toggleSidebar === undefined ? [] : [{ key: 'b', mod: true, message: handlers.toggleSidebar, label: 'sidebar', whileTyping: true }]),
    ...(handlers.toggleInspector === undefined ? [] : [{ key: 'i', mod: true, message: handlers.toggleInspector, label: 'inspector', whileTyping: true }]),
];

const hintBar = <Msg>(h: OpenTui.H<Msg>, hints: readonly KeyHint[], tokens: TuiTokens, keyPrefix = 'hint') =>
    Array.isReadonlyArrayNonEmpty(hints) &&
    h.box.style({ flexDirection: 'row', gap: 2 }).children(
        hints.map((hint) =>
            h.text
                .key(`${keyPrefix}-${hint.keys}-${hint.label}`)
                .style(tokens.textStyle('muted'))
                .children(h.span.style(tokens.textStyle('primary', { bold: true })).children(hint.keys), ` ${hint.label}`),
        ),
    );

const barStyle = (tokens: TuiTokens): OpenTui.TagStyleMap['box'] => ({ width: '100%', height: 1, flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', paddingX: 1, ...(tokens.surface.elevated === undefined ? undefined : { backgroundColor: tokens.surface.elevated }) });

const statusBar = <Msg>(h: OpenTui.H<Msg>, options: StatusBarProps<Msg>) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const hints = options.hints ?? (options.shortcuts === undefined ? [] : hintsFrom(options.shortcuts, options.platform));
    const activityText = Activity.match(options.activity ?? Activity.Idle(), {
        Idle: () => undefined,
        Busy: ({ label, count }) => (count === undefined ? `${tokens.chrome.activeIndicator} ${label}` : `${tokens.chrome.activeIndicator} ${label} (${count})`),
    });
    return h.box.style(barStyle(tokens)).children(
        h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(tokens.textStyle('accent', { bold: true })).children(`[${options.mode}]`), options.route !== undefined && h.text.style(tokens.textStyle('secondary')).children(options.route)),
        hintBar(h, hints, tokens),
        Match.value({ activity: activityText, detail: options.detail }).pipe(
            Match.when({ activity: Match.defined }, ({ activity }) => h.text.style(tokens.textStyle('warning', { bold: true })).children(activity)),
            Match.when({ detail: Match.defined }, ({ detail }) => h.text.style(tokens.textStyle('muted')).children(detail)),
            Match.orElse(() => false as const),
        ),
    );
};

const renderPaneBox = <Msg, R>(
    h: OpenTui.H<Msg>,
    pane: ShellPane,
    context: { readonly activePane: ShellPane; readonly tokens: TuiTokens; readonly onFocusPane?: ((pane: ShellPane) => Msg) | undefined },
    options: { readonly style: OpenTui.TagStyleMap['box']; readonly title?: string | undefined; readonly content: OpenTui.NoTextInput<Msg, R> },
) => {
    const focused = pane === context.activePane;
    const box = h.box
        .style({ ...context.tokens.panelStyle({ focused }), flexDirection: 'column', focusable: true, ...options.style })
        .title(options.title !== undefined && focused ? `${context.tokens.chrome.focusIndicator} ${options.title}` : options.title)
        .children(options.content);
    return context.onFocusPane === undefined ? box : box.on('mousedown', context.onFocusPane(pane));
};

const view = <Msg, Route = never, N extends View.Content<never, unknown> = never, RS = never, RM = never, RI = never, RO = never>(
    h: OpenTui.H<Msg>,
    options: {
        readonly title: string;
        readonly subtitle?: string | undefined;
        readonly headerRight?: string | undefined;
        readonly activePane: ShellPane;
        readonly tokens?: TuiTokens | undefined;
        readonly sidebar?: SidePanel<Msg, RS> | undefined;
        readonly main: { readonly _tag: 'Stack'; readonly title?: string | undefined; readonly entries: RouterStack.Stack<Route>; readonly screen: RouterStack.ScreensOptions<Route, N>['screen'] } | { readonly _tag: 'Content'; readonly title?: string | undefined; readonly content: OpenTui.NoTextInput<Msg, RM> };
        readonly inspector?: SidePanel<Msg, RI> | undefined;
        readonly statusBar: StatusBarProps<Msg>;
        readonly overlay?: OpenTui.NoTextInput<Msg, RO> | undefined;
        readonly onFocusPane?: ((pane: ShellPane) => Msg) | undefined;
    },
) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const paneContext = { activePane: options.activePane, tokens, onFocusPane: options.onFocusPane };
    const { main } = options;
    const mainContent: OpenTui.NoTextInput<Msg, RM | View.Requirements<N>> =
        main._tag === 'Stack'
            ? RouterStack.Screens(h, {
                  entries: main.entries,
                  screen: (s, entry, covered) =>
                      s
                          .el('box')
                          .prop('visible', !covered)
                          .prop('flexGrow', 1)
                          .children(main.screen(s, entry, covered)),
              })
            : main.content;
    return h.box
        .style({ width: '100%', height: '100%', flexDirection: 'column', ...(tokens.surface.canvas === undefined ? undefined : { backgroundColor: tokens.surface.canvas }) })
        .children(
            h.box
                .style(barStyle(tokens))
                .children(
                    h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(tokens.textStyle('primary', { bold: true })).children(options.title), options.subtitle !== undefined && h.text.style(tokens.textStyle('muted')).children(options.subtitle)),
                    options.headerRight !== undefined && h.text.style(tokens.textStyle('accent')).children(options.headerRight),
                ),
            h.box
                .style({ flexGrow: 1, width: '100%', flexDirection: 'row' })
                .children(
                    options.sidebar !== undefined && options.sidebar.visible !== false && renderPaneBox(h, 'sidebar', paneContext, { style: { width: options.sidebar.width ?? 28 }, title: options.sidebar.title, content: options.sidebar.content }),
                    renderPaneBox(h, 'main', paneContext, { style: { flexGrow: 1 }, title: options.main.title, content: mainContent }),
                    options.inspector !== undefined && options.inspector.visible !== false && renderPaneBox(h, 'inspector', paneContext, { style: { width: options.inspector.width ?? 32 }, title: options.inspector.title, content: options.inspector.content }),
                ),
            statusBar(h, { ...options.statusBar, tokens: options.statusBar.tokens ?? tokens }),
            options.overlay ?? false,
        );
};

const AppShell = { Pane, Activity, visiblePanes, cycleFocus, shortcuts, formatShortcut, hintsFrom, hintBar, statusBar, view } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
