import { OpenTui } from '@effect/ui-opentui';
import type { ColorScheme } from '@rasm/color/scheme';
import { Array, Option, Predicate, Record, Schema } from 'effect';
import { RouterStack, UiSchema, type View } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';
import { KeyHints } from '#/widgets/hints';
import { CommandPalette } from '#/widgets/palette';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ground = { bars: 'panel', panes: 'canvas' } as const satisfies Record.ReadonlyRecord<string, (typeof ColorScheme.Ground)['Type']>;

const STEPS = { next: 1, previous: -1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Pane = Schema.Literals(['sidebar', 'main', 'inspector']);

const Side = Pane.pick(['sidebar', 'inspector']);

const Event = UiSchema.TaggedEnum({ Focused: { pane: Pane }, Toggled: { pane: Side }, Executed: { id: CommandPalette.Command.fields.id } });

class Props extends Schema.Opaque<Props>()(
    Schema.Struct({
        title: Schema.String,
        subtitle: Schema.String.pipe(Schema.optionalKey),
        focus: Pane,
        titles: Schema.Record(Pane, Schema.String.pipe(Schema.optionalKey)).pipe(Schema.optionalKey),
        hidden: Side.pipe(Schema.Array, Schema.optionalKey),
        toggles: Schema.Record(Side, Schema.String.pipe(Schema.optionalKey)).pipe(Schema.optionalKey),
        palette: CommandPalette.props.pipe(Schema.optionalKey),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const arrange = ({ focus, hidden = [] }: Props) => {
    const order = Array.difference(Pane.literals, hidden);
    return { order, focused: Array.contains(order, focus) ? focus : 'main' };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const component = OpenTui.component({ name: 'AppShell', props: Props, model: Schema.Null, message: Event, events: Event, slots: [...Pane.literals, 'header', 'status'], reads: { theme: Theme.shared, viewport: Overlay.shared.viewport } }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    onPropsChange: (props) => {
        const { focused } = arrange(props);
        return focused === props.focus ? undefined : Event.Focused({ pane: focused });
    },
    subscriptions: ({ props }) => {
        const { order, focused } = arrange(props);
        return [
            Predicate.isTupleOfAtLeast(order, 2) &&
                KeyMap.subscribe(
                    Record.collect(STEPS, (on, step) => {
                        const pane = KeyMap.cycle(order, focused, step);
                        return { on, message: Event.Focused({ pane }), desc: props.titles?.[pane] };
                    }),
                    'fallback',
                ),
            KeyMap.subscribe(
                Side.literals.flatMap((pane) =>
                    Option.fromUndefinedOr(props.toggles?.[pane]).pipe(
                        Option.map((chord) => ({ on: { chord }, message: Event.Toggled({ pane }), desc: props.titles?.[pane] })),
                        Option.toArray,
                    ),
                ),
            ),
        ];
    },
    view: (h) => {
        const { theme, viewport } = h.reads;
        const { title, subtitle, titles, palette } = h.props;
        const { order, focused } = arrange(h.props);
        const placed = Option.exists(viewport, ({ width }) => width < Theme.measure) ? Array.of(focused) : order;
        const bar = { ...theme.stack('row', 'group'), ...theme.inset('inset'), backgroundColor: theme.color(ground.bars, ground.bars), justifyContent: 'space-between', flexShrink: 0, overflow: 'hidden' } as const;
        const line = { wrapMode: 'none', truncate: true } as const;
        return h.box.style({ flexDirection: 'column', ...Option.getOrUndefined(viewport) }).children(
            h.box
                .style(bar)
                .children(
                    h.box
                        .style({ ...theme.stack('row', 'inset'), overflow: 'hidden' })
                        .children(h.text.style({ ...theme.text('foreground', { ground: ground.bars, emphasis: { bold: true } }), ...line }).children(title), subtitle !== undefined && h.text.style({ ...theme.text('muted', { ground: ground.bars }), ...line }).children(subtitle)),
                    h.box.style({ flexShrink: 0 }).children(h.slots.header),
                ),
            h.box.style({ flexDirection: 'row', flexGrow: 1 }).children(
                Pane.literals.map((pane) =>
                    h.box
                        .key(pane)
                        .style({
                            ...theme.frame({ ground: ground.panes, focused: pane === focused, title: titles?.[pane] }),
                            ...theme.inset('inset'),
                            flexDirection: 'column',
                            flexBasis: 0,
                            flexGrow: Array.contains(Side.literals, pane) ? 1 : placed.length,
                            visible: Array.contains(placed, pane),
                            focusable: pane !== focused,
                        })
                        .on('focus', Event.Focused({ pane }))
                        .children(h.slots[pane]),
                ),
            ),
            h.box.style(bar).children(h.box.style({ flexShrink: 0 }).children(h.slots.status), KeyHints(h, { props: { ground: ground.bars } })),
            palette !== undefined && CommandPalette(h, { props: palette, onEmit: { Executed: ({ id }) => Event.Executed({ id }), Dismissed: () => undefined } }),
        );
    },
});

const AppShell = Object.assign(component, {
    Pane,
    Side,
    ground,
    screens: <Msg, Route, N extends View.Content<never, unknown>>(h: OpenTui.H<Msg>, { entries, screen }: RouterStack.ScreensOptions<Route, N>) =>
        RouterStack.Screens(h, {
            entries,
            screen: (s, entry, covered) =>
                s
                    .el('box')
                    .prop('visible', !covered)
                    .prop('flexGrow', 1)
                    .children(screen(s, entry, covered)),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
