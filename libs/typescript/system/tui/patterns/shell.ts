import process from 'node:process';
import type { OpenTui, OpenTuiKeyboard } from '@effect/ui-opentui';
import { TextAttributes } from '@opentui/core';
import { Array, Option, Record, Schema } from 'effect';
import { RouterStack, UiSchema, type View } from 'effect/ui';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type ShortcutHint<Msg> = OpenTuiKeyboard.Shortcut<Msg> & { readonly label: string; readonly hidden?: boolean | undefined };
type KeyHint = { readonly keys: string; readonly label: string };
type Panel<Msg, R = never> = { readonly title?: string | undefined; readonly width?: number | `${number}%` | undefined; readonly visible?: boolean | undefined; readonly content: OpenTui.NoTextInput<Msg, R> };

interface StatusBarProps<Msg> {
    readonly mode: string;
    readonly route?: string | undefined;
    readonly hints?: readonly KeyHint[] | undefined;
    readonly shortcuts?: readonly ShortcutHint<Msg>[] | undefined;
    readonly activity?: (typeof Activity)['Type'] | undefined;
    readonly detail?: string | undefined;
    readonly tokens?: TuiTokens | undefined;
    readonly platform?: NodeJS.Platform | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const Pane = Schema.Literals(['sidebar', 'main', 'inspector']);
const Activity = UiSchema.TaggedEnum({ Idle: {}, Busy: { label: Schema.String, count: Schema.optionalKey(Schema.Int) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatShortcut = <Msg>(shortcut: OpenTuiKeyboard.Shortcut<Msg>, platform: NodeJS.Platform = process.platform): string => {
    const held = { mod: shortcut.mod === true, ctrl: shortcut.mod !== true && shortcut.ctrl === true, meta: shortcut.mod !== true && shortcut.meta === true, option: shortcut.option === true, shift: shortcut.shift === true };
    const label = Option.getOrElse(Record.get<string, string>({ return: '⏎', enter: '⏎', escape: 'Esc', tab: 'Tab', space: 'Space', backspace: '⌫', delete: 'Del', up: '↑', down: '↓', left: '←', right: '→', pageup: 'PgUp', pagedown: 'PgDn', home: 'Home', end: 'End' }, shortcut.key.toLowerCase()), () =>
        shortcut.key.length === 1 ? shortcut.key : shortcut.key.toUpperCase(),
    );
    return [
        ...Record.values(Record.filter(platform === 'darwin' ? { mod: '⌘', ctrl: 'Ctrl+', meta: '⌘', option: '⌥', shift: 'Shift+' } : { mod: 'Ctrl+', ctrl: 'Ctrl+', meta: 'Meta+', option: 'Alt+', shift: 'Shift+' }, (_, modifier) => held[modifier])),
        held.mod || held.ctrl || held.meta ? label.toUpperCase() : label,
    ].join('');
};

const hintsFrom = <Msg>(shortcuts: readonly ShortcutHint<Msg>[], platform: NodeJS.Platform = process.platform): readonly KeyHint[] =>
    Record.collect(
        Array.groupBy(
            shortcuts.filter((shortcut) => shortcut.hidden !== true),
            (shortcut) => shortcut.label,
        ),
        (label, group) => ({ keys: Array.dedupe(group.map((shortcut) => formatShortcut(shortcut, platform))).join('/'), label }),
    );

const hintBar = <Msg>(h: OpenTui.H<Msg>, hints: readonly KeyHint[], tokens: TuiTokens) =>
    Array.isReadonlyArrayNonEmpty(hints) &&
    h.box.style({ flexDirection: 'row', gap: 2 }).children(
        hints.map((hint) =>
            h.text
                .key(`${hint.keys}-${hint.label}`)
                .style(tokens.textStyle('muted'))
                .children(h.span.style(tokens.textStyle('foreground', TextAttributes.BOLD)).children(hint.keys), ` ${hint.label}`),
        ),
    );

const barStyle = (tokens: TuiTokens): OpenTui.TagStyleMap['box'] => ({ width: '100%', height: 1, flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', paddingX: 1, backgroundColor: tokens.colors.elevated });

const statusBar = <Msg>(h: OpenTui.H<Msg>, { tokens = TuiTokens.dark, ...options }: StatusBarProps<Msg>) =>
    h.box.style(barStyle(tokens)).children(
        h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(tokens.textStyle('accent', TextAttributes.BOLD)).children(`[${options.mode}]`), options.route !== undefined && h.text.style(tokens.textStyle('secondary')).children(options.route)),
        hintBar(h, options.hints ?? hintsFrom(options.shortcuts ?? [], options.platform), tokens),
        Activity.match(options.activity ?? Activity.Idle(), {
            Idle: () => options.detail !== undefined && h.text.style(tokens.textStyle('muted')).children(options.detail),
            Busy: ({ label, count }) => h.text.style(tokens.textStyle('warning', TextAttributes.BOLD)).children(count === undefined ? `${tokens.chrome.activeIndicator} ${label}` : `${tokens.chrome.activeIndicator} ${label} (${count})`),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppShell = {
    Pane,
    Activity,
    visiblePanes: (shown: { readonly sidebar: boolean; readonly inspector: boolean }): readonly (typeof Pane)['Type'][] => Pane.literals.filter((pane) => pane === 'main' || shown[pane]),
    cycleFocus: (current: (typeof Pane)['Type'], panes: readonly (typeof Pane)['Type'][], step: 1 | -1 = 1): (typeof Pane)['Type'] => {
        const index = panes.indexOf(current);
        return panes.at(index === -1 ? 0 : (index + step) % panes.length) ?? 'main';
    },
    shortcuts: <Msg>(messages: { readonly nextPane: Msg; readonly previousPane: Msg; readonly toggleSidebar?: Msg | undefined; readonly toggleInspector?: Msg | undefined }): readonly ShortcutHint<Msg>[] => [
        { key: 'tab', shift: true, message: messages.previousPane, label: 'prev pane', whileTyping: false },
        { key: 'tab', shift: false, message: messages.nextPane, label: 'next pane', whileTyping: false },
        ...(messages.toggleSidebar === undefined ? [] : [{ key: 'b', mod: true, message: messages.toggleSidebar, label: 'sidebar', whileTyping: true }]),
        ...(messages.toggleInspector === undefined ? [] : [{ key: 'i', mod: true, message: messages.toggleInspector, label: 'inspector', whileTyping: true }]),
    ],
    formatShortcut,
    hintsFrom,
    hintBar,
    statusBar,
    screens: <Msg, Route, N extends View.Content<never, unknown>>(h: OpenTui.H<Msg>, { entries, screen }: { readonly entries: RouterStack.Stack<Route>; readonly screen: RouterStack.ScreensOptions<Route, N>['screen'] }) =>
        RouterStack.Screens(h, {
            entries,
            screen: (s, entry, covered) =>
                s
                    .el('box')
                    .prop('visible', !covered)
                    .prop('flexGrow', 1)
                    .children(screen(s, entry, covered)),
        }),
    view: <Msg, RS = never, RM = never, RI = never, RO = never>(
        h: OpenTui.H<Msg>,
        options: {
            readonly title: string;
            readonly subtitle?: string | undefined;
            readonly headerRight?: string | undefined;
            readonly activePane: (typeof Pane)['Type'];
            readonly tokens?: TuiTokens | undefined;
            readonly sidebar?: Panel<Msg, RS> | undefined;
            readonly main: Omit<Panel<Msg, RM>, 'width' | 'visible'>;
            readonly inspector?: Panel<Msg, RI> | undefined;
            readonly statusBar: StatusBarProps<Msg>;
            readonly overlay?: OpenTui.NoTextInput<Msg, RO> | undefined;
            readonly onFocusPane?: ((pane: (typeof Pane)['Type']) => Msg) | undefined;
        },
    ) => {
        const tokens = options.tokens ?? TuiTokens.dark;
        const pane = <R>(name: (typeof Pane)['Type'], { title, content, ...size }: { readonly title?: string | undefined; readonly content: OpenTui.NoTextInput<Msg, R>; readonly width?: number | `${number}%`; readonly flexGrow?: number }) => {
            const focused = name === options.activePane;
            const box = h.box
                .style({ ...tokens.panelStyle({ focused }), flexDirection: 'column', focusable: true, ...size })
                .title(title !== undefined && focused ? `${tokens.chrome.focusIndicator} ${title}` : title)
                .children(content);
            return options.onFocusPane === undefined ? box : box.on('mousedown', options.onFocusPane(name));
        };
        return h.box
            .style({ width: '100%', height: '100%', flexDirection: 'column', backgroundColor: tokens.colors.canvas })
            .children(
                h.box
                    .style(barStyle(tokens))
                    .children(
                        h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(tokens.textStyle('foreground', TextAttributes.BOLD)).children(options.title), options.subtitle !== undefined && h.text.style(tokens.textStyle('muted')).children(options.subtitle)),
                        options.headerRight !== undefined && h.text.style(tokens.textStyle('accent')).children(options.headerRight),
                    ),
                h.box
                    .style({ flexGrow: 1, width: '100%', flexDirection: 'row' })
                    .children(
                        options.sidebar !== undefined && options.sidebar.visible !== false && pane('sidebar', { title: options.sidebar.title, content: options.sidebar.content, width: options.sidebar.width ?? 28 }),
                        pane('main', { title: options.main.title, content: options.main.content, flexGrow: 1 }),
                        options.inspector !== undefined && options.inspector.visible !== false && pane('inspector', { title: options.inspector.title, content: options.inspector.content, width: options.inspector.width ?? 32 }),
                    ),
                statusBar(h, { ...options.statusBar, tokens: options.statusBar.tokens ?? tokens }),
                options.overlay ?? false,
            );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
