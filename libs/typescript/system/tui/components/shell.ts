import type { OpenTui } from '@effect/ui-opentui';
import { TextAttributes } from '@opentui/core';
import { Array, Option, Schema } from 'effect';
import { RouterStack, type View } from 'effect/ui';
import { Progress } from '#/components/progress';
import { KeyMap } from '#/keymap';
import type { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Panel<Msg, R = never> = { readonly title?: string | undefined; readonly width?: number | `${number}%` | undefined; readonly content: OpenTui.NoTextInput<Msg, R> };

// --- [MODELS] --------------------------------------------------------------------------

const Pane = Schema.Literals(['sidebar', 'main', 'inspector']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppShell = {
    Pane,
    panes: (shown: Readonly<Record<Exclude<(typeof Pane)['Type'], 'main'>, boolean>>): Array.NonEmptyReadonlyArray<(typeof Pane)['Type']> =>
        Array.prepend(
            Pane.literals.filter((pane): pane is Exclude<(typeof Pane)['Type'], 'main'> => pane !== 'main' && shown[pane]),
            'main',
        ),
    keys: <Msg>({ next, previous, sidebar, inspector }: { readonly next: Msg; readonly previous: Msg; readonly sidebar?: Msg | undefined; readonly inspector?: Msg | undefined }) =>
        KeyMap.subscribe([
            { key: 'tab', message: next },
            { key: 'shift+tab', message: previous },
            ...Option.fromUndefinedOr(sidebar).pipe(
                Option.map((message) => ({ key: 'mod+b', message, whileTyping: true })),
                Option.toArray,
            ),
            ...Option.fromUndefinedOr(inspector).pipe(
                Option.map((message) => ({ key: 'mod+i', message, whileTyping: true })),
                Option.toArray,
            ),
        ]),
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
            readonly theme: Theme;
            readonly title: string;
            readonly subtitle?: string | undefined;
            readonly focus: (typeof Pane)['Type'];
            readonly sidebar?: Panel<Msg, RS> | undefined;
            readonly main: Omit<Panel<Msg, RM>, 'width'>;
            readonly inspector?: Panel<Msg, RI> | undefined;
            readonly status: { readonly mode: string; readonly route?: string | undefined; readonly detail?: string | undefined; readonly hints: Parameters<typeof KeyMap.help>[1]; readonly activity?: (typeof Progress.props)['Type'] | undefined };
            readonly overlay?: OpenTui.NoTextInput<Msg, RO> | undefined;
            readonly onFocus?: ((pane: (typeof Pane)['Type']) => Msg) | undefined;
        },
    ) => {
        const { theme, status } = options;
        const bar = { width: '100%', height: 1, flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', paddingX: 1, gap: 2, backgroundColor: theme.color('elevated') } as const;
        const pane = <R>(name: (typeof Pane)['Type'], { title, content, width }: Panel<Msg, R>) => {
            const box = h.box
                .style({ ...theme.box({ focused: name === options.focus }), flexDirection: 'column', focusable: true, ...(width === undefined ? { flexGrow: name === 'main' ? 1 : 0 } : { width, flexShrink: 0 }) })
                .title(title)
                .children(content);
            return options.onFocus === undefined ? box : box.on('mousedown', options.onFocus(name));
        };
        return h.box
            .style({ width: '100%', height: '100%', flexDirection: 'column', backgroundColor: theme.color('canvas') })
            .children(
                h.box
                    .style(bar)
                    .children(
                        h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(theme.text('foreground', TextAttributes.BOLD)).children(options.title), options.subtitle !== undefined && h.text.style(theme.text('muted')).children(options.subtitle)),
                        status.route !== undefined && h.text.style(theme.text('secondary')).children(status.route),
                    ),
                h.box.style({ flexGrow: 1, width: '100%', flexDirection: 'row' }).children(options.sidebar !== undefined && pane('sidebar', options.sidebar), pane('main', options.main), options.inspector !== undefined && pane('inspector', options.inspector)),
                h.box
                    .style(bar)
                    .children(
                        h.text.style(theme.text('accent', TextAttributes.BOLD)).children(status.mode),
                        KeyMap.help(h, status.hints, theme),
                        Option.fromUndefinedOr(status.activity).pipe(Option.match({ onNone: () => status.detail !== undefined && h.text.style(theme.text('muted')).children(status.detail), onSome: (activity) => Progress(h, { props: activity }) })),
                    ),
                options.overlay ?? false,
            );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
