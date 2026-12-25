import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Order, Schema } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';
import { KeyHints } from '#/widgets/key-hints';

// --- [TYPES] ---------------------------------------------------------------------------

const Pane = Schema.Struct({ title: Schema.optional(Schema.String), toggleKey: Schema.optional(Schema.String), grow: Schema.optional(Schema.Finite), hidden: Schema.optional(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const defineAppShell = <const Names extends Array.NonEmptyReadonlyArray<string>>(names: Names & ([Extract<Names[number], 'header' | 'status'>] extends [never] ? unknown : { readonly 'the shell itself draws header and status': never })) => {
    const Name = Schema.Literals<Names>(names);
    const Event = UiSchema.TaggedEnum({ Focused: { pane: Name }, Toggled: { pane: Name } });
    const Props = Schema.Struct({ title: Schema.String, subtitle: Schema.optional(Schema.String), focus: Name, panes: Schema.optional(Schema.Record(Name, Schema.optional(Pane))), breakpoint: Schema.optional(Schema.Int), barGround: Schema.optional(ColorScheme.Background) });
    const outlet = (name: Names[number] | 'header' | 'status'): View.Outlet => ({ _tag: 'Outlet', name });
    const paneLayout = ({ focus, panes }: (typeof Props)['Type']) => {
        const all = names.map((name: Names[number]) => {
            const pane: typeof Pane.Type | undefined = panes?.[name];
            return { name, ...pane };
        });
        const visiblePanes = all.filter(({ hidden }) => hidden !== true);
        const widestPane = Array.match(visiblePanes, {
            onEmpty: () => focus,
            onNonEmpty: (some) =>
                Array.max(
                    some,
                    Order.mapInput(Order.Number, ({ grow = 1 }) => grow),
                ).name,
        });
        return { all, visiblePanes, focused: visiblePanes.some(({ name }) => name === focus) ? focus : widestPane };
    };
    return OpenTui.component({ name: 'AppShell', props: Props, model: Schema.Null, message: Event, events: Event, slots: [...names, 'header', 'status'], reads: { ...TuiTheme.reads, viewport: TuiScreen.shared.viewport } }).make({
        init: () => null,
        update: ($, event) => $.emit(event),
        onPropsChange: (props) => {
            const { focused } = paneLayout(props);
            return focused === props.focus ? undefined : Event.Focused({ pane: focused });
        },
        subscriptions: ({ props }) => {
            const { all, visiblePanes, focused } = paneLayout(props);
            return [
                Array.isReadonlyArrayNonEmpty(visiblePanes) &&
                    visiblePanes.length > 1 &&
                    TuiKeymap.subscribe(
                        TuiKeymap.navigationShortcuts(
                            Array.map(visiblePanes, ({ name }) => name),
                            focused,
                            { message: (pane) => Event.Focused({ pane }), title: (pane) => props.panes?.[pane]?.title },
                        ),
                        'fallback',
                    ),
                TuiKeymap.subscribe(all.flatMap(({ name, title, toggleKey }) => Array.fromNullishOr(toggleKey).map((key) => ({ on: { key }, message: Event.Toggled({ pane: name }), title })))),
            ];
        },
        view: (h) => {
            const theme = TuiTheme.from(h.reads);
            const { viewport } = h.reads;
            const { title, subtitle, breakpoint = theme.measure, barGround = 'panel' } = h.props;
            const { all, visiblePanes, focused } = paneLayout(h.props);
            const visibleNames = viewport.width < breakpoint ? [focused] : visiblePanes.map(({ name }) => name);
            const bars = theme.on(barGround);
            const bar = { ...bars.stack('row', 'group'), ...bars.inset('inset'), ...bars.paint({ backgroundColor: barGround }), justifyContent: 'space-between', flexShrink: 0, overflow: 'hidden' } as const;
            const line = { wrapMode: 'none', truncate: true } as const;
            return h.box.style({ flexDirection: 'column', ...viewport }).children(
                h.box
                    .style(bar)
                    .onMount(TuiScreen.reserve({ side: 'top' }))
                    .children(
                        h.box.style({ ...bars.stack('row', 'inset'), overflow: 'hidden' }).children(h.text.style({ ...bars.text('neutral-text', { bold: true }), ...line }).children(title), subtitle !== undefined && h.text.style({ ...bars.text('muted'), ...line }).children(subtitle)),
                        h.box.style({ flexShrink: 0 }).children(outlet('header')),
                    ),
                h.box.style({ flexDirection: 'row', flexGrow: 1 }).children(
                    all.map(({ name, grow = 1, title: caption }) =>
                        h.box
                            .key(name)
                            .style({ ...theme.box({ focused: name === focused, title: caption }), ...theme.inset('inset'), flexDirection: 'column', flexBasis: 0, flexGrow: grow, visible: visibleNames.includes(name), focusable: name !== focused })
                            .on('focus', Event.Focused({ pane: name }))
                            .children(outlet(name)),
                    ),
                ),
                h.box
                    .style(bar)
                    .onMount(TuiScreen.reserve({ side: 'bottom' }))
                    .children(h.box.style({ flexShrink: 0 }).children(outlet('status')), TuiTheme.Surface(h, { props: { ground: barGround }, view: () => KeyHints(h, { props: { justifyContent: 'flex-end' } }) })),
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineAppShell };
