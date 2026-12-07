import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { Query } from '@rasm/search/query';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { AppShell } from '#/patterns/shell';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type ShortcutHint<Msg> = ReturnType<typeof AppShell.shortcuts<Msg>>[number];

// --- [MODELS] --------------------------------------------------------------------------

class Command extends Schema.Opaque<Command>()(Schema.Struct({ id: Schema.String, title: Schema.String, category: Schema.optionalKey(Schema.String), keywords: Schema.String.pipe(Schema.Array, Schema.optionalKey), shortcut: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) {}

const State = Schema.Struct({ open: Schema.Boolean, query: Schema.String, cursor: Schema.Int });
const Message = UiSchema.TaggedEnum({ Opened: {}, Closed: {}, QueryChanged: { value: Schema.String }, MovedNext: {}, MovedPrevious: {}, Confirmed: {}, ClickedItem: { id: Schema.String } });
const Event = UiSchema.TaggedEnum({ Executed: { id: Schema.String }, Dismissed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampCursor = (cursor: number, length: number): number => (length <= 0 ? 0 : Math.max(0, Math.min(length - 1, cursor)));

const rank = (query: string, commands: readonly Command[]): readonly Command[] =>
    Query.rank(
        query,
        commands.filter((command) => command.disabled !== true),
        (command) => [command.title, ...(command.category === undefined ? [] : [command.category]), ...(command.keywords ?? [])],
    );

const triggerShortcuts = <Msg>(onOpen: Msg, options?: { readonly colon?: boolean | undefined }): readonly ShortcutHint<Msg>[] => [{ key: 'k', mod: true, message: onOpen, label: 'commands', whileTyping: true }, ...(options?.colon === false ? [] : [{ key: ':', message: onOpen, label: 'commands', whileTyping: false }])];

const openShortcuts = <Msg>(handlers: { readonly close: Msg; readonly next: Msg; readonly previous: Msg; readonly confirm: Msg }): readonly ShortcutHint<Msg>[] => [
    { key: 'escape', message: handlers.close, label: 'close', whileTyping: true },
    { key: 'down', message: handlers.next, label: 'next', repeat: true, whileTyping: true },
    { key: 'up', message: handlers.previous, label: 'prev', repeat: true, whileTyping: true },
    { key: 'return', message: handlers.confirm, label: 'run', whileTyping: true },
];

const PALETTE_HINTS = AppShell.hintsFrom(openShortcuts({ close: 0, next: 0, previous: 0, confirm: 0 }));

const render = <Msg>(
    h: OpenTui.H<Msg>,
    options: {
        readonly open: boolean;
        readonly query: string;
        readonly cursor: number;
        readonly commands: readonly Command[];
        readonly placeholder?: string | undefined;
        readonly title?: string | undefined;
        readonly maxVisible?: number | undefined;
        readonly tokens?: TuiTokens | undefined;
        readonly onQueryChange: (value: string) => Msg;
        readonly onConfirm: Msg;
        readonly onSelectItem?: ((id: string) => Msg) | undefined;
    },
) => {
    if (!options.open) {
        return h.box.visible(false);
    }
    const tokens = options.tokens ?? TuiTokens.dark;
    const maxVisible = options.maxVisible ?? 10;
    const visible = Array.take(rank(options.query, options.commands), maxVisible);
    const active = clampCursor(options.cursor, visible.length);
    return h.box
        .style({ ...tokens.panelStyle({ focused: true, elevated: true }), position: 'absolute', top: 2, left: '15%', width: '70%', zIndex: 100, flexDirection: 'column', paddingX: 1, paddingY: 1, gap: 1, ...(tokens.surface.overlay === undefined ? undefined : { backgroundColor: tokens.surface.overlay }) })
        .title(options.title ?? 'Command Palette')
        .children(
            h.input
                .style(tokens.inputStyle())
                .value(options.query)
                .placeholder(options.placeholder ?? 'Type a command…')
                .focused(true)
                .on('input', ({ value }) => options.onQueryChange(value))
                .on('enter', options.onConfirm),
            h.scrollbox.style({ flexDirection: 'column', maxHeight: maxVisible, scrollY: true }).children(
                Array.isReadonlyArrayEmpty(visible)
                    ? h.text.style(tokens.textStyle('muted')).children('No matching commands')
                    : visible.map((command, index) => {
                          const selected = index === active;
                          const rowStyle = selected ? tokens.selectedRowStyle(true) : { box: {}, text: tokens.textStyle('primary') };
                          const row = h.box
                              .key(command.id)
                              .style({ ...rowStyle.box, flexDirection: 'row', justifyContent: 'space-between', width: '100%', paddingX: 1 })
                              .children(
                                  h.box
                                      .style({ flexDirection: 'row', gap: 1 })
                                      .children(
                                          h.text.style(selected ? rowStyle.text : tokens.textStyle('muted')).children(selected ? tokens.chrome.selectionIndicator : ' '),
                                          command.category !== undefined && h.text.style(tokens.textStyle('accent')).children(`[${command.category}]`),
                                          h.text.style(rowStyle.text).children(command.title),
                                      ),
                                  command.shortcut !== undefined && h.text.style(tokens.textStyle('muted')).children(command.shortcut),
                              );
                          return options.onSelectItem === undefined ? row : row.on('mousedown', options.onSelectItem(command.id));
                      }),
            ),
            AppShell.hintBar(h, PALETTE_HINTS, tokens, 'palette-hint'),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const initialState = (open = false) => ({ open, query: '', cursor: 0 });

const component = OpenTui.component({
    name: 'CommandPalette',
    props: Schema.Struct({
        commands: Schema.Array(Command),
        open: Schema.optionalKey(Schema.Boolean),
        title: Schema.optionalKey(Schema.String),
        placeholder: Schema.optionalKey(Schema.String),
        maxVisible: Schema.optionalKey(Schema.Int),
        colonTrigger: Schema.optionalKey(Schema.Boolean),
        tokens: Schema.optionalKey(TuiTokens),
    }),
    model: State,
    message: Message,
    events: Event,
}).make({
    init: ($) => initialState($.props.open === true),
    onPropsChange: (props, previous) => {
        if (props.open === previous.open || props.open === undefined) {
            return;
        }
        return props.open ? Message.Opened() : Message.Closed();
    },
    update: ($, message) => {
        const ranked = Array.take(rank($.model.query, $.props.commands), $.props.maxVisible ?? 10);
        return Message.match(message, {
            Opened: () => initialState(true),
            Closed: () => $.set(initialState(false)).emit(Event.Dismissed()),
            QueryChanged: ({ value }) => $.evolve({ query: value, cursor: 0 }),
            MovedNext: () => $.evolve({ cursor: ranked.length === 0 ? 0 : ($.model.cursor + 1) % ranked.length }),
            MovedPrevious: () => $.evolve({ cursor: ranked.length === 0 ? 0 : ($.model.cursor - 1 + ranked.length) % ranked.length }),
            Confirmed: () => {
                const chosen = ranked[clampCursor($.model.cursor, ranked.length)];
                return chosen === undefined ? $.model : $.set(initialState(false)).emit(Event.Executed({ id: chosen.id }));
            },
            ClickedItem: ({ id }) => $.set(initialState(false)).emit(Event.Executed({ id })),
        });
    },
    subscriptions: ({ model, props }) => [
        !model.open && OpenTuiSubscription.shortcuts(triggerShortcuts(Message.Opened(), { colon: props.colonTrigger })),
        model.open && OpenTuiSubscription.shortcuts(openShortcuts<(typeof Message)['Type']>({ close: Message.Closed(), next: Message.MovedNext(), previous: Message.MovedPrevious(), confirm: Message.Confirmed() })),
    ],
    view: (h, model) => render(h, { ...h.props, ...model, onQueryChange: (value) => Message.QueryChanged({ value }), onConfirm: Message.Confirmed(), onSelectItem: (id) => Message.ClickedItem({ id }) }),
});

const CommandPalette = Object.assign(component, { Command, State, Message, Event, rank, triggerShortcuts, openShortcuts, render });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
